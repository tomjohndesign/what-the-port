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

    func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine {
        if let existing, existing.provider == .boat {
            let id = try CloudHTTP.encodeSegment(existing.id)
            do {
                let state = try await self.state(of: id)
                if state == "archived" || state == "archiving" || state == "stopped" || state == "stopping" || state == "error" {
                    _ = try await http.object("POST", "sandboxes/\(id)/resume", json: [String: Any]())
                }
                try await waitUntilReady(id)
                // Restart the safety stop: now + lifetime.
                _ = try? await http.object("PATCH", "sandboxes/\(id)", json: ["ttlSeconds": Self.lifetime])
                return existing
            } catch CloudError.http(let status, _) where allowCreate && (status == 404 || status == 409) {
                // Deleted, or its stopped disk expired after 14 days: start a fresh one.
            } catch CloudError.http(let status, let message) where !allowCreate && status == 409 {
                // Transitional state (e.g. archiving/stopping) during return: retryable, never replace with blank VM.
                throw CloudError.transient("boat sandbox is busy: \(message)")
            }
        }
        guard allowCreate else {
            throw CloudError.unexpectedResponse("The boat sandbox for this hand-over is no longer available.")
        }
        let created = try await http.object("POST", "sandboxes", json: [
            "ttlSeconds": Self.lifetime,
            "labels": ["app": "whattheport"],
        ] as [String: Any], timeout: 120)
        guard let sandbox = created["sandbox"] as? [String: Any], let id = sandbox["id"] as? String else {
            throw CloudError.unexpectedResponse("boat didn't return a sandbox id")
        }
        try await waitUntilReady(try CloudHTTP.encodeSegment(id))
        return CloudMachine(provider: .boat, id: id)
    }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let id = try CloudHTTP.encodeSegment(machine.id)
        let result = try await http.object("POST", "sandboxes/\(id)/commands", json: [
            "command": Self.wrap(script),
            "timeoutSeconds": min(max(timeout, 1), 600),
        ], timeout: TimeInterval(min(timeout, 600) + 90))
        let stdout = result["stdout"] as? String ?? ""
        let stderr = result["stderr"] as? String ?? ""
        if result["timedOut"] as? Bool == true { throw CloudError.timedOut(String(script.prefix(60))) }
        return CloudCommandResult(exitCode: result["exitCode"] as? Int, stdout: stdout, output: stdout + stderr)
    }

    func start(_ script: String, on machine: CloudMachine) async throws -> String {
        let id = try CloudHTTP.encodeSegment(machine.id)
        let result = try await http.object("POST", "sandboxes/\(id)/commands", json: [
            "command": Self.wrap(script),
            "detached": true,
        ], timeout: 120)
        guard let process = result["processId"] as? Int else { throw CloudError.unexpectedResponse("boat didn't start the command") }
        return String(process)
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool {
        let id = try CloudHTTP.encodeSegment(machine.id)
        let cmd = try CloudHTTP.encodeSegment(handle)
        let status = try await http.object("GET", "sandboxes/\(id)/commands/\(cmd)", query: ["tailBytes": "1"])
        return status["running"] as? Bool ?? false
    }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        let id = try CloudHTTP.encodeSegment(machine.id)
        let staging = "/tmp/whattheport-\(UUID().uuidString.prefix(8)).tgz"
        let link = try await http.object("POST", "sandboxes/\(id)/files/upload-url", json: ["path": staging, "ttlSeconds": 900])
        guard let string = link["url"] as? String, let url = URL(string: string) else { throw CloudError.unexpectedResponse("boat didn't return an upload URL") }
        _ = try await CloudHTTP.transfer("PUT", url: url, body: archive)
        // Always delete the staging tarball containing the OAuth token even if tar fails.
        let unpackScript = """
        trap 'rm -f \(Shell.quote(staging))' EXIT
        mkdir -p \(Shell.quote(directory)) && tar -xzf \(Shell.quote(staging)) -C \(Shell.quote(directory))
        """
        let unpack = try await run(unpackScript, on: machine, timeout: 300)
        guard unpack.succeeded else { throw CloudError.commandFailed(unpack.output) }
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data {
        let id = try CloudHTTP.encodeSegment(machine.id)
        let link = try await http.object("POST", "sandboxes/\(id)/files/download-url", json: ["path": path, "ttlSeconds": 900])
        guard let string = link["url"] as? String, let url = URL(string: string) else { throw CloudError.unexpectedResponse("boat didn't return a download URL") }
        return try await CloudHTTP.transfer("GET", url: url)
    }

    func stop(_ machine: CloudMachine) async throws {
        let id = try CloudHTTP.encodeSegment(machine.id)
        _ = try await http.object("POST", "sandboxes/\(id)/stop", json: [String: Any]())
    }

    // MARK: - Helpers

    /// A forgotten sandbox stops itself after this long. Its disk is kept, so
    /// work still comes back when the Mac wakes later.
    static let lifetime = 2 * 3600

    private func state(of encodedID: String) async throws -> String {
        let info = try await http.object("GET", "sandboxes/\(encodedID)")
        return (info["sandbox"] as? [String: Any])?["state"] as? String ?? ""
    }

    private func waitUntilReady(_ encodedID: String) async throws {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            switch try await state(of: encodedID) {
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
