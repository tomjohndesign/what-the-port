import Foundation

/// Vercel Sandbox through its REST API, for Macs without the Vercel CLI, https://vercel.com/docs/rest-api/sandboxes.
/// WhatThePort uses one named, persistent sandbox: stopping it snapshots the
/// files, and fetching it with `resume=true` starts a new session from them.
/// Commands and files address the current session, so each call looks it up.
struct VercelSandboxProvider: CloudProvider {
    let kind = CloudProviderKind.vercel
    private let http: CloudHTTP
    private let teamID: String?
    private let projectID: String

    init(token: String, teamID: String?, projectID: String) {
        http = CloudHTTP(base: URL(string: "https://api.vercel.com")!, headers: ["Authorization": "Bearer \(token)"])
        let team = teamID?.trimmingCharacters(in: .whitespaces)
        self.teamID = team?.isEmpty == false ? team : nil
        self.projectID = projectID.trimmingCharacters(in: .whitespaces)
    }

    private var scope: [String: String] { teamID.map { ["teamId": $0] } ?? [:] }

    func verify() async throws {
        _ = try await http.object("GET", "v2/sandboxes", query: scope.merging(["projectId": projectID, "limit": "1"]) { $1 })
    }

    func wake(existing: CloudMachine?, name: String) async throws -> CloudMachine {
        let machine = CloudMachine(provider: .vercel, id: existing?.provider == .vercel ? existing!.id : name)
        do {
            let found = try await http.object("GET", "v2/sandboxes/\(machine.id)",
                                              query: scope.merging(["projectId": projectID, "resume": "true"]) { $1 }, timeout: 120)
            try await waitForSession(in: found)
            return machine
        } catch CloudError.http(let status, _) where status == 404 {
            // Not created yet.
        }
        // Pro and Enterprise allow 24-hour sessions, Hobby 45 minutes.
        var created: [String: Any]?
        for timeout in [24 * 3_600_000, 45 * 60_000] {
            do {
                created = try await http.object("POST", "v4/sandboxes", query: scope, json: [
                    "name": machine.id,
                    "projectId": projectID,
                    "persistent": true,
                    "timeout": timeout,
                    "resources": ["vcpus": 2, "memory": 4096],
                    "tags": ["app": "whattheport"],
                ] as [String: Any], timeout: 180)
                break
            } catch CloudError.http(let status, _) where status == 400 || status == 402 || status == 403 {
                continue
            }
        }
        guard let created else { throw CloudError.unexpectedResponse("Vercel didn't create the sandbox") }
        try await waitForSession(in: created)
        return machine
    }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let session = try await currentSession(of: machine)
        let data = try await http.request("POST", "v2/sandboxes/sessions/\(session)/cmd", query: scope, json: [
            "command": "bash",
            "args": ["-c", script],
            "wait": true,
            "logs": true,
            "timeout": timeout * 1000,
        ] as [String: Any], timeout: TimeInterval(timeout + 60))
        var output = "", stdout = ""
        var exitCode: Int?
        for line in CloudHTTP.ndjson(data) {
            if let chunk = line["data"] as? String {
                output += chunk
                if line["stream"] as? String != "stderr" { stdout += chunk }
            }
            if let command = line["command"] as? [String: Any], let code = command["exitCode"] as? Int { exitCode = code }
        }
        return CloudCommandResult(exitCode: exitCode, stdout: stdout, output: output)
    }

    func start(_ script: String, on machine: CloudMachine) async throws -> String {
        let session = try await currentSession(of: machine)
        let result = try await http.object("POST", "v2/sandboxes/sessions/\(session)/cmd", query: scope, json: [
            "command": "bash",
            "args": ["-c", script],
            "timeout": 24 * 3_600_000,
        ] as [String: Any])
        guard let command = result["command"] as? [String: Any], let id = command["id"] as? String else {
            throw CloudError.unexpectedResponse("Vercel didn't start the command")
        }
        return id
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool {
        let session = try await currentSession(of: machine)
        let result = try await http.object("GET", "v2/sandboxes/sessions/\(session)/cmd/\(handle)", query: scope)
        let command = result["command"] as? [String: Any]
        return command?["exitCode"] == nil || command?["exitCode"] is NSNull
    }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        let prepare = try await run("mkdir -p \(shellQuote(directory))", on: machine, timeout: 30)
        guard prepare.succeeded else { throw CloudError.commandFailed(prepare.output) }
        let session = try await currentSession(of: machine)
        _ = try await http.request("POST", "v2/sandboxes/sessions/\(session)/fs/write", query: scope, body: archive,
                                   contentType: "application/gzip", extraHeaders: ["x-cwd": directory], timeout: 600)
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data {
        let session = try await currentSession(of: machine)
        return try await http.request("POST", "v2/sandboxes/sessions/\(session)/fs/read", query: scope, json: ["path": path], timeout: 600)
    }

    func stop(_ machine: CloudMachine) async throws {
        let session = try await currentSession(of: machine)
        _ = try await http.object("POST", "v2/sandboxes/sessions/\(session)/stop", query: scope, json: [String: Any]())
    }

    // MARK: - Sessions

    private func currentSession(of machine: CloudMachine) async throws -> String {
        let found = try await http.object("GET", "v2/sandboxes/\(machine.id)", query: scope.merging(["projectId": projectID]) { $1 })
        guard let sandbox = found["sandbox"] as? [String: Any], let session = sandbox["currentSessionId"] as? String else {
            throw CloudError.unexpectedResponse("Vercel sandbox has no running session")
        }
        return session
    }

    private func waitForSession(in response: [String: Any]) async throws {
        let session = (response["session"] as? [String: Any])?["id"] as? String
            ?? (response["sandbox"] as? [String: Any])?["currentSessionId"] as? String
        guard let session else { throw CloudError.unexpectedResponse("Vercel didn't return a session") }
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            let info = try await http.object("GET", "v2/sandboxes/sessions/\(session)", query: scope)
            switch (info["session"] as? [String: Any])?["status"] as? String {
            case "running": return
            case "failed", "aborted", "stopped": throw CloudError.unexpectedResponse("Vercel couldn't start the sandbox")
            default: await cloudPause(1)
            }
        }
        throw CloudError.timedOut("Vercel Sandbox")
    }
}
