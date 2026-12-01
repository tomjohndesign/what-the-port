import Foundation

/// boat (boat.dev) through its REST API, https://docs.boat.dev/api/v1.md.
/// Sandboxes are full Ubuntu VMs; stopping one snapshots its disk, and
/// resuming brings the same disk back in a few seconds.
struct BoatProvider: CloudProvider {
    let kind = CloudProviderKind.boat
    private let http: CloudHTTP

    init(apiKey: String) {
        http = CloudHTTP(base: URL(string: "https://boat.dev/api/v1")!, headers: ["Authorization": "Bearer \(apiKey)"])
    }

    func verify() async throws {
        _ = try await http.object("GET", "me")
    }

    func wake(existing: CloudMachine?, name: String) async throws -> CloudMachine {
        if let existing, existing.provider == .boat {
            do {
                let state = try await self.state(of: existing.id)
                if state == "archived" || state == "archiving" || state == "error" {
                    _ = try await http.object("POST", "sandboxes/\(existing.id)/resume", json: [String: Any]())
                }
                try await waitUntilReady(existing.id)
                // Restart the safety stop: now + 12 hours.
                _ = try? await http.object("PATCH", "sandboxes/\(existing.id)", json: ["ttlSeconds": Self.lifetime])
                return existing
            } catch CloudError.http(let status, _) where status == 404 || status == 409 {
                // Deleted, or its stopped disk expired after 14 days: start a fresh one.
            }
        }
        let created = try await http.object("POST", "sandboxes", json: [
            "ttlSeconds": Self.lifetime,
            "labels": ["app": "whattheport"],
        ] as [String: Any], timeout: 120)
        guard let sandbox = created["sandbox"] as? [String: Any], let id = sandbox["id"] as? String else {
            throw CloudError.unexpectedResponse("boat didn't return a sandbox id")
        }
        try await waitUntilReady(id)
        return CloudMachine(provider: .boat, id: id)
    }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let result = try await http.object("POST", "sandboxes/\(machine.id)/commands", json: [
            "command": Self.wrap(script),
            "timeoutSeconds": min(max(timeout, 1), 600),
        ], timeout: TimeInterval(min(timeout, 600) + 90))
        let stdout = result["stdout"] as? String ?? ""
        let stderr = result["stderr"] as? String ?? ""
        if result["timedOut"] as? Bool == true { throw CloudError.timedOut(String(script.prefix(60))) }
        return CloudCommandResult(exitCode: result["exitCode"] as? Int, stdout: stdout, output: stdout + stderr)
    }

    func start(_ script: String, on machine: CloudMachine) async throws -> String {
        let result = try await http.object("POST", "sandboxes/\(machine.id)/commands", json: [
            "command": Self.wrap(script),
            "detached": true,
        ], timeout: 120)
        guard let process = result["processId"] as? Int else { throw CloudError.unexpectedResponse("boat didn't start the command") }
        return String(process)
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool {
        let status = try await http.object("GET", "sandboxes/\(machine.id)/commands/\(handle)", query: ["tailBytes": "1"])
        return status["running"] as? Bool ?? false
    }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        let staging = "/tmp/whattheport-\(UUID().uuidString.prefix(8)).tgz"
        let link = try await http.object("POST", "sandboxes/\(machine.id)/files/upload-url", json: ["path": staging, "ttlSeconds": 900])
        guard let string = link["url"] as? String, let url = URL(string: string) else { throw CloudError.unexpectedResponse("boat didn't return an upload URL") }
        _ = try await CloudHTTP.transfer("PUT", url: url, body: archive)
        let unpack = try await run("mkdir -p \(shellQuote(directory)) && tar -xzf \(staging) -C \(shellQuote(directory)) && rm -f \(staging)",
                                   on: machine, timeout: 300)
        guard unpack.succeeded else { throw CloudError.commandFailed(unpack.output) }
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data {
        let link = try await http.object("POST", "sandboxes/\(machine.id)/files/download-url", json: ["path": path, "ttlSeconds": 900])
        guard let string = link["url"] as? String, let url = URL(string: string) else { throw CloudError.unexpectedResponse("boat didn't return a download URL") }
        return try await CloudHTTP.transfer("GET", url: url)
    }

    func stop(_ machine: CloudMachine) async throws {
        _ = try await http.object("POST", "sandboxes/\(machine.id)/stop", json: [String: Any]())
    }

    // MARK: - Helpers

    /// A forgotten sandbox stops itself after this long. Its disk is kept, so
    /// work still comes back when the Mac wakes later.
    static let lifetime = 12 * 3600

    private func state(of id: String) async throws -> String {
        let info = try await http.object("GET", "sandboxes/\(id)")
        return (info["sandbox"] as? [String: Any])?["state"] as? String ?? ""
    }

    private func waitUntilReady(_ id: String) async throws {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            switch try await state(of: id) {
            case "ready", "idle", "running": return
            case "error", "cancelled": throw CloudError.unexpectedResponse("boat couldn't start the sandbox")
            default: await cloudPause(1)
            }
        }
        throw CloudError.timedOut("boat")
    }

    /// boat runs the command through a shell; base64 keeps any script intact.
    static func wrap(_ script: String) -> String {
        "echo \(Data(script.utf8).base64EncodedString()) | base64 -d | bash"
    }
}

/// Single-quotes a value for bash.
func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
