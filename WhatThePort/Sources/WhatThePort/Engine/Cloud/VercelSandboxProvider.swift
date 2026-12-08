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

    /// Bounded session timeouts (2h on Pro/Enterprise, 45m on Hobby).
    private static let sessionTimeoutsMs = [2 * 3_600_000, 45 * 60_000]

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

    func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine {
        let machine = CloudMachine(provider: .vercel, id: existing?.provider == .vercel ? existing!.id : name)
        let encodedID = try CloudHTTP.encodeSegment(machine.id)
        do {
            let found = try await http.object("GET", "v2/sandboxes/\(encodedID)",
                                              query: scope.merging(["projectId": projectID, "resume": "true"]) { $1 }, timeout: 120)
            try await waitForSession(in: found)
            return machine
        } catch CloudError.http(let status, _) where allowCreate && status == 404 {
            // Not created yet.
        }
        guard allowCreate else {
            throw CloudError.unexpectedResponse("The Vercel sandbox for this hand-over is no longer available.")
        }
        var created: [String: Any]?
        var lastError: Error?
        for timeout in Self.sessionTimeoutsMs {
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
            } catch let error as CloudError {
                // Hobby tier rejects timeouts over 45m with HTTP 400, 402, or 403; retry with shorter cap
                // while preserving Vercel's real error if the shorter cap also fails.
                if case .http(let status, _) = error, status == 400 || status == 402 || status == 403 {
                    lastError = error
                    continue
                }
                throw error
            }
        }
        guard let created else {
            throw lastError ?? CloudError.unexpectedResponse("Vercel didn't create the sandbox")
        }
        try await waitForSession(in: created)
        return machine
    }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let session = try CloudHTTP.encodeSegment(try await currentSession(of: machine))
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
        let session = try CloudHTTP.encodeSegment(try await currentSession(of: machine))
        var result: [String: Any]?
        var lastError: Error?
        for timeout in Self.sessionTimeoutsMs {
            do {
                result = try await http.object("POST", "v2/sandboxes/sessions/\(session)/cmd", query: scope, json: [
                    "command": "bash",
                    "args": ["-c", script],
                    "timeout": timeout,
                ] as [String: Any])
                break
            } catch let error as CloudError {
                if case .http(let status, _) = error, status == 400 || status == 402 || status == 403 {
                    lastError = error
                    continue
                }
                throw error
            }
        }
        guard let result else {
            throw lastError ?? CloudError.unexpectedResponse("Vercel didn't start the command")
        }
        guard let command = result["command"] as? [String: Any], let id = command["id"] as? String else {
            throw CloudError.unexpectedResponse("Vercel didn't start the command")
        }
        return id
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool {
        let session = try CloudHTTP.encodeSegment(try await currentSession(of: machine))
        let cmd = try CloudHTTP.encodeSegment(handle)
        let result = try await http.object("GET", "v2/sandboxes/sessions/\(session)/cmd/\(cmd)", query: scope)
        let command = result["command"] as? [String: Any]
        return command?["exitCode"] == nil || command?["exitCode"] is NSNull
    }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        let prepare = try await run("mkdir -p \(Shell.quote(directory))", on: machine, timeout: 30)
        guard prepare.succeeded else { throw CloudError.commandFailed(prepare.output) }
        let session = try CloudHTTP.encodeSegment(try await currentSession(of: machine))
        _ = try await http.request("POST", "v2/sandboxes/sessions/\(session)/fs/write", query: scope, body: archive,
                                   contentType: "application/gzip", extraHeaders: ["x-cwd": directory], timeout: 600)
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data {
        let session = try CloudHTTP.encodeSegment(try await currentSession(of: machine))
        return try await http.request("POST", "v2/sandboxes/sessions/\(session)/fs/read", query: scope,
                                      json: ["path": path], timeout: 600, maxBytes: CloudHTTP.maxDownloadBytes)
    }

    func stop(_ machine: CloudMachine) async throws {
        let session = try CloudHTTP.encodeSegment(try await currentSession(of: machine))
        _ = try await http.object("POST", "v2/sandboxes/sessions/\(session)/stop", query: scope, json: [String: Any]())
    }

    // MARK: - Sessions

    private func currentSession(of machine: CloudMachine) async throws -> String {
        let encodedID = try CloudHTTP.encodeSegment(machine.id)
        let found = try await http.object("GET", "v2/sandboxes/\(encodedID)", query: scope.merging(["projectId": projectID]) { $1 })
        guard let sandbox = found["sandbox"] as? [String: Any], let session = sandbox["currentSessionId"] as? String else {
            throw CloudError.unexpectedResponse("Vercel sandbox has no running session")
        }
        return session
    }

    private func waitForSession(in response: [String: Any]) async throws {
        let rawSession = (response["session"] as? [String: Any])?["id"] as? String
            ?? (response["sandbox"] as? [String: Any])?["currentSessionId"] as? String
        guard let rawSession else { throw CloudError.unexpectedResponse("Vercel didn't return a session") }
        let session = try CloudHTTP.encodeSegment(rawSession)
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
