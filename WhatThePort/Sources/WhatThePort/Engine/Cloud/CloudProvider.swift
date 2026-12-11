import Foundation

/// The cloud computers WhatThePort can hand agent sessions to. Each runs in the
/// person's own account, so WhatThePort never pays for or sees the machine time.
enum CloudProviderKind: String, CaseIterable, Codable, Identifiable {
    case vercel, boat

    var id: String { rawValue }

    var name: String {
        switch self {
        case .boat: return "boat"
        case .vercel: return "Vercel Sandbox"
        }
    }

    /// Where to create the key the provider needs.
    var keyURL: URL {
        switch self {
        case .boat: return URL(string: "https://docs.boat.dev/api-keys")!
        case .vercel: return URL(string: "https://vercel.com/account/settings/tokens")!
        }
    }

    func provider(credentials: CloudCredentials) throws -> CloudProvider {
        switch self {
        case .boat:
            guard let key = credentials.boatKey, !key.isEmpty else { throw CloudError.missingCredentials(self) }
            return BoatProvider(apiKey: key)
        case .vercel:
            // Prefer explicit token+project when provided if the CLI isn't installed,
            // or the Vercel CLI when available.
            if let cli = VercelCLI.find() { return VercelCLIProvider(cli: cli) }
            guard let token = credentials.vercelToken, !token.isEmpty,
                  let project = credentials.vercelProject, !project.isEmpty else { throw CloudError.missingCredentials(self) }
            return VercelSandboxProvider(token: token, teamID: credentials.vercelTeam, projectID: project)
        }
    }
}

/// Everything needed to sign in to a provider. Keys come from the Keychain;
/// the Vercel team and project aren't secret and live in UserDefaults.
struct CloudCredentials {
    var boatKey: String?
    var vercelToken: String?
    var vercelTeam: String?
    var vercelProject: String?

    static func load() -> CloudCredentials {
        CloudCredentials(boatKey: CloudKeychain.read(.boat),
                         vercelToken: CloudKeychain.read(.vercel),
                         vercelTeam: UserDefaults.standard.string(forKey: Preferences.cloudVercelTeam),
                         vercelProject: UserDefaults.standard.string(forKey: Preferences.cloudVercelProject))
    }
}

/// A cloud computer that one hand-over uses. `id` is boat's sandbox id or the
/// Vercel sandbox's name; both survive a stop, so the same machine is resumed
/// next time and keeps its installed tools.
struct CloudMachine: Codable, Equatable {
    let provider: CloudProviderKind
    let id: String
}

struct CloudCommandResult {
    let exitCode: Int?
    /// What the script printed, for reading results.
    let stdout: String
    /// stdout and stderr together, for error messages.
    let output: String
    var succeeded: Bool { exitCode == 0 }
}

/// What every provider can do. Commands run in bash on Linux as an ordinary
/// user that can `sudo` without a password.
protocol CloudProvider: Sendable {
    var kind: CloudProviderKind { get }

    /// Checks the key works without creating anything.
    func verify() async throws

    /// Resumes `existing` if it's still there. When `allowCreate` is true, creates
    /// a new machine labelled with `name` if none exists; when false (e.g. during
    /// return), fails rather than spinning up a blank machine.
    func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine

    /// Runs a bash script and waits for it, up to `timeout` seconds.
    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult

    /// Starts a bash script in the background and returns its handle.
    func start(_ script: String, on machine: CloudMachine) async throws -> String

    /// Whether a command from `start` is still running.
    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool

    /// Unpacks a gzipped tarball into `directory`, creating it.
    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws

    /// Unpacks a tarball like `upload`, then runs `script`. A provider that can
    /// do both in one round trip saves seconds the Mac may not have.
    func upload(archive: Data, into directory: String, then script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult

    /// Reads one file, bounded by `CloudHTTP.maxDownloadBytes`.
    func download(_ path: String, from machine: CloudMachine) async throws -> Data

    /// Stops the machine, keeping its disk, so billing stops.
    func stop(_ machine: CloudMachine) async throws
}

extension CloudProvider {
    func upload(archive: Data, into directory: String, then script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        try await upload(archive: archive, into: directory, on: machine)
        return try await run(script, on: machine, timeout: timeout)
    }

    func wake(existing: CloudMachine?, name: String) async throws -> CloudMachine {
        try await wake(existing: existing, name: name, allowCreate: true)
    }
}

enum CloudError: LocalizedError {
    case missingCredentials(CloudProviderKind)
    case missingClaudeToken
    case damagedClaudeToken
    case rejectedClaudeToken
    /// The Mac was about to sleep before the project had been copied.
    case outOfTime
    /// The Mac slept, or the app quit, after Claude had stopped to move.
    case interruptedBySleep
    case http(status: Int, message: String)
    case unexpectedResponse(String)
    case transient(String)
    case timedOut(String)
    case commandFailed(String)
    case notGitRepository(String)
    case tooLarge(Int)
    case gitFailed(String)

    /// Errors that can resolve on retry (e.g. Wi-Fi reconnecting after wake).
    var isTransient: Bool {
        switch self {
        case .transient, .timedOut: return true
        case .http(let status, _): return status == 408 || status == 429 || (500...599).contains(status)
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .missingCredentials(let kind):
            return kind == .vercel ? L10n.text("Install the Vercel CLI and run vercel login, or add a token in Settings → Cloud.")
                                   : L10n.format("Add your %@ key in Settings → Cloud.", kind.name)
        case .missingClaudeToken:
            return L10n.text("Add a Claude Code token in Settings → Cloud.")
        case .damagedClaudeToken:
            return L10n.text("The saved Claude Code token is incomplete. Get a new one in Settings → Cloud.")
        case .rejectedClaudeToken:
            return L10n.text("Claude Code didn't accept the saved token. Get a new one in Settings → Cloud.")
        case .interruptedBySleep:
            return L10n.text("The Mac went to sleep before Claude could start in the cloud.")
        case .outOfTime:
            return L10n.text("The Mac went to sleep before the project was copied, so Claude carries on here.")
        case .http(let status, let message): return status == 401 || status == 403
            ? L10n.text("The cloud provider didn't accept the key.")
            : "HTTP \(status): \(message)"
        case .unexpectedResponse(let detail), .transient(let detail): return detail
        case .timedOut(let step): return L10n.format("Timed out: %@", step)
        case .commandFailed(let output): return output
        case .notGitRepository(let path): return L10n.format("%@ isn't a Git repository.", path)
        case .tooLarge(let megabytes): return L10n.format("The project is %d MB, too large to copy.", megabytes)
        case .gitFailed(let detail): return detail
        }
    }
}

/// Small JSON-over-HTTPS client shared by the providers.
struct CloudHTTP: Sendable {
    static let maxDownloadBytes = 250 * 1024 * 1024

    let base: URL
    let headers: [String: String]
    var session: URLSession = .shared

    static func encodeSegment(_ value: String) throws -> String {
        guard !value.isEmpty, value != ".", value != "..",
              let encoded = value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) else {
            throw CloudError.unexpectedResponse("Invalid cloud identifier: \(value)")
        }
        return encoded
    }

    func request(_ method: String, _ path: String, query: [String: String] = [:], json: Any? = nil,
                 body: Data? = nil, contentType: String? = nil, extraHeaders: [String: String] = [:],
                 timeout: TimeInterval = 60, maxBytes: Int? = nil) async throws -> Data {
        guard var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw CloudError.unexpectedResponse("Invalid URL path: \(path)")
        }
        let items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        if !items.isEmpty { components.queryItems = items }
        guard let url = components.url else {
            throw CloudError.unexpectedResponse("Invalid URL components: \(path)")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        for (name, value) in headers.merging(extraHeaders, uniquingKeysWith: { $1 }) { request.setValue(value, forHTTPHeaderField: name) }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let body {
            request.httpBody = body
            if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CloudError.http(status: status, message: Self.errorMessage(in: data))
        }
        if let maxBytes, data.count > maxBytes {
            throw CloudError.tooLarge(data.count / 1_048_576)
        }
        return data
    }

    func object(_ method: String, _ path: String, query: [String: String] = [:], json: Any? = nil,
                timeout: TimeInterval = 60) async throws -> [String: Any] {
        let data = try await request(method, path, query: query, json: json, timeout: timeout)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudError.unexpectedResponse("\(method) \(path)")
        }
        return object
    }

    /// Plain PUT or GET to a presigned HTTPS URL, with no auth headers.
    static func transfer(_ method: String, url: URL, body: Data? = nil, timeout: TimeInterval = 600,
                         maxBytes: Int = maxDownloadBytes) async throws -> Data {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
            throw CloudError.unexpectedResponse("Refusing non-HTTPS transfer URL")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        let (data, response): (Data, URLResponse)
        if let body {
            (data, response) = try await URLSession.shared.upload(for: request, from: body)
        } else {
            (data, response) = try await URLSession.shared.data(for: request)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw CloudError.http(status: status, message: errorMessage(in: data)) }
        if body == nil, data.count > maxBytes {
            throw CloudError.tooLarge(data.count / 1_048_576)
        }
        return data
    }

    static func errorMessage(in data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = object["message"] as? String { return message }
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let error = object["error"] as? String { return error }
        }
        return String(decoding: data.prefix(300), as: UTF8.self)
    }

    /// Splits newline-delimited JSON into objects, skipping anything else.
    static func ndjson(_ data: Data) -> [[String: Any]] {
        data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
    }
}

/// Waits between polls without blocking a thread.
func cloudPause(_ seconds: Double) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}
