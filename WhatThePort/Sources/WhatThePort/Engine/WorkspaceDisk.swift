import Foundation

/// How much disk each Conductor or Pane workspace folder takes, measured with
/// `du` off the main thread and cached per folder. Servers in the same
/// workspace share one measurement.
@MainActor
final class WorkspaceDisk: ObservableObject {
    @Published private(set) var sizes: [String: UInt64] = [:]
    private var measuredAt: [String: Date] = [:]
    @Published private(set) var inFlight = Set<String>()
    /// One `du` at a time, so a list of workspaces doesn't hammer the disk.
    private let queue = DispatchQueue(label: "com.whattheport.disk", qos: .utility)

    /// Background refreshes for the list are this far apart.
    static let listMaxAge: TimeInterval = 10 * 60

    private var showsInList: Bool { UserDefaults.standard.bool(forKey: Preferences.workspaceDiskInList) }

    func size(for server: Server) -> UInt64? {
        server.workspacePath.flatMap { sizes[$0] }
    }

    /// "1.2 GB" or "642 MB": one decimal, so a 10 GB+ workspace still fits under the memory.
    nonisolated static func format(_ size: UInt64) -> String {
        let parts = Format.total(size)
        return "\(parts.number) \(parts.unit)"
    }

    /// True while the first measurement of the server's workspace is running.
    func isMeasuring(_ server: Server) -> Bool {
        guard let path = server.workspacePath else { return false }
        return sizes[path] == nil && inFlight.contains(path)
    }

    /// Refreshes every server's workspace when the list shows sizes.
    func refreshForList(_ servers: [Server]) {
        guard showsInList else { return }
        servers.forEach { refresh($0, maxAge: Self.listMaxAge) }
    }

    /// Measures again if the cached size is older than `maxAge`.
    func refresh(_ server: Server, maxAge: TimeInterval) {
        guard let path = server.workspacePath, !inFlight.contains(path) else { return }
        if let measured = measuredAt[path], Date().timeIntervalSince(measured) < maxAge { return }
        inFlight.insert(path)
        queue.async {
            let folder = Self.measurableFolder(path)
            let size = folder.flatMap(Self.measure)
            Task { @MainActor in
                // A deleted workspace drops its size; a failed or slow `du` keeps the last one.
                if folder == nil { self.sizes[path] = nil } else if let size { self.sizes[path] = size }
                self.measuredAt[path] = Date()
                self.inFlight.remove(path)
            }
        }
    }

    // MARK: - Measuring

    /// A workspace is a project folder. Never walk the whole disk or home
    /// folder, which a stray environment variable could point at. Returns the
    /// folder with symlinks resolved, which is what `du` is given.
    nonisolated static func measurableFolder(_ path: String, home: String = NSHomeDirectory()) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().standardizedFileURL.path
        // APFS is usually case-insensitive, so /users/me is still the home folder.
        let excluded = ["/", resolvedHome, "/Users", "/Volumes", "/System", "/Applications", "/private", "/var", "/tmp"]
        guard !excluded.contains(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return folder
    }

    nonisolated static func isMeasurable(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        measurableFolder(path, home: home) != nil
    }

    /// `du -skx` counts allocated blocks, so sparse and compressed files count
    /// what they really take, and it stays on the workspace's own volume.
    nonisolated static func measure(_ path: String) -> UInt64? {
        // `du` exits 1 when some files can't be read but still prints the total.
        guard let result = Shell.run("/usr/bin/du", arguments: ["-skx", "--", path], timeout: 60) else { return nil }
        return parse(String(decoding: result.output, as: UTF8.self))
    }

    /// The first field of `du -sk`'s last line, in kilobytes.
    nonisolated static func parse(_ output: String) -> UInt64? {
        guard let line = output.split(whereSeparator: \.isNewline).last,
              let field = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
              let kilobytes = UInt64(field) else { return nil }
        return kilobytes * 1024
    }
}
