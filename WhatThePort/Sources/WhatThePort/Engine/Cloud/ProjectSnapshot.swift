import Foundation

/// Git plumbing for a hand-over. Nothing here touches the person's index,
/// branch or files until the cloud's work comes back, and then only when the
/// project is exactly as it was left.
///
/// Going out, the project's current state, uncommitted and untracked files
/// included and ignored files (`.env`, `node_modules`) left out, is written
/// to a commit with a private index and kept under `refs/whattheport/`.
/// `git archive` of that commit is what's copied to the cloud.
///
/// Coming back, the cloud sends one binary diff against that commit. If the
/// project still matches it, the diff goes into the working tree as ordinary
/// uncommitted changes. If anything changed meanwhile, the diff becomes a
/// commit on its own branch instead, for the person to merge.
struct ProjectSnapshot: Codable, Equatable {
    let root: String
    let branch: String?
    let commit: String
    let tree: String
    let ref: String

    static let maximumBytes = 200 * 1024 * 1024

    enum Outcome: Equatable {
        case unchanged
        case applied(files: Int)
        case branch(name: String, files: Int)
    }

    /// The repository that holds `directory`.
    static func root(of directory: String) throws -> String {
        let result = Git.run(["rev-parse", "--show-toplevel"], in: directory)
        guard result.status == 0, !result.output.isEmpty else { throw CloudError.notGitRepository(directory) }
        return result.output
    }

    /// `keep` pins the snapshot with a private ref until `release`, so Git
    /// can't clean it up. One only read straight away doesn't need that.
    static func take(root: String, id: String, keep: Bool = true) throws -> ProjectSnapshot {
        let head = Git.run(["rev-parse", "--verify", "-q", "HEAD"], in: root)
        let parent = head.status == 0 ? head.output : nil
        let tree = try currentTree(root: root)
        var arguments = ["commit-tree", tree, "-m", "WhatThePort hand-over"]
        if let parent { arguments += ["-p", parent] }
        let commit = try Git.required(arguments, in: root, environment: Git.identity)
        let ref = "refs/whattheport/handover/\(id)"
        if keep { _ = try Git.required(["update-ref", ref, commit], in: root) }
        let branch = Git.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root)
        return ProjectSnapshot(root: root, branch: branch.status == 0 ? branch.output : nil, commit: commit, tree: tree, ref: ref)
    }

    /// The tree the working directory would commit to right now, from a copy
    /// of the index so `git add` doesn't stage anything for real.
    static func currentTree(root: String) throws -> String {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let indexPath = Git.run(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: root).output
        if FileManager.default.fileExists(atPath: indexPath) {
            try FileManager.default.copyItem(atPath: indexPath, toPath: scratch.path)
        }
        let environment = ["GIT_INDEX_FILE": scratch.path]
        _ = try Git.required(["add", "-A", "."], in: root, environment: environment)
        return try Git.required(["write-tree"], in: root, environment: environment)
    }

    /// The snapshot as a gzipped tarball.
    func archive() throws -> Data {
        let result = Git.runData(["archive", "--format=tar.gz", commit], in: root)
        guard result.status == 0 else { throw CloudError.gitFailed(result.error) }
        guard result.data.count <= Self.maximumBytes else { throw CloudError.tooLarge(result.data.count / 1_048_576) }
        return result.data
    }

    /// What changed in the project since `earlier`, as a patch.
    func changes(since earlier: ProjectSnapshot) throws -> Data {
        guard tree != earlier.tree else { return Data() }
        // No renames, and nothing from the person's own diff settings, so `git apply` reads it anywhere.
        let result = Git.runData(["diff", "--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                                  "--src-prefix=a/", "--dst-prefix=b/", earlier.tree, tree], in: root)
        guard result.status == 0 else { throw CloudError.gitFailed(result.error) }
        return result.data
    }

    /// The bytes Git tracks in the project, to copy small projects first.
    static func size(of root: String) -> Int {
        Git.run(["ls-tree", "-r", "-l", "HEAD"], in: root).output.split(separator: "\n").reduce(0) { total, line in
            total + (line.split(whereSeparator: \.isWhitespace).dropFirst(3).first.flatMap { Int($0) } ?? 0)
        }
    }

    /// Brings the cloud's diff home. `stamp` names the branch if one is needed.
    func apply(patch: URL, stamp: String) throws -> Outcome {
        let size = (try? FileManager.default.attributesOfItem(atPath: patch.path)[.size] as? Int) ?? 0
        guard size > 0 else { return .unchanged }
        let files = Git.run(["apply", "--numstat", patch.path], in: root).output
            .split(separator: "\n").count

        if (try? Self.currentTree(root: root)) == tree {
            let applied = Git.run(["apply", "--binary", "--whitespace=nowarn", patch.path], in: root)
            if applied.status == 0 { return .applied(files: files) }
        }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let environment = ["GIT_INDEX_FILE": scratch.path]
        _ = try Git.required(["read-tree", commit], in: root, environment: environment)
        _ = try Git.required(["apply", "--cached", "--binary", "--whitespace=nowarn", patch.path], in: root, environment: environment)
        let newTree = try Git.required(["write-tree"], in: root, environment: environment)
        let result = try Git.required(["commit-tree", newTree, "-p", commit, "-m", "Work from the cloud while the lid was closed"],
                                      in: root, environment: Git.identity)
        var baseName = Self.branchName(base: branch, stamp: stamp)
        // Avoid git ref D/F conflict when a local branch named `wtp` already exists.
        if Git.run(["rev-parse", "--verify", "-q", "refs/heads/wtp"], in: root).status == 0 {
            baseName = baseName.replacingOccurrences(of: "wtp/", with: "wtp-")
        }
        var name = baseName
        var suffix = 2
        while Git.run(["rev-parse", "--verify", "-q", "refs/heads/\(name)"], in: root).status == 0 {
            name = baseName + "-\(suffix)"
            suffix += 1
        }
        _ = try Git.required(["branch", name, result], in: root)
        return .branch(name: name, files: files)
    }

    /// Drops the private ref once the work is home.
    func release() {
        _ = Git.run(["update-ref", "-d", ref], in: root)
    }

    static func branchName(base: String?, stamp: String) -> String {
        let leaf = base.map { "-" + ($0.split(separator: "/").last.map(String.init) ?? $0) } ?? ""
        return "wtp/cloud\(leaf)-\(stamp)"
    }
}

/// Runs `git` from the Command Line Tools without a shell.
enum Git {
    struct Result {
        let status: Int32
        let output: String
        let error: String
    }

    /// Commits WhatThePort makes itself carry this author, so they work even
    /// where `user.name` isn't set.
    static let identity = [
        "GIT_AUTHOR_NAME": "WhatThePort", "GIT_AUTHOR_EMAIL": "whattheport@localhost",
        "GIT_COMMITTER_NAME": "WhatThePort", "GIT_COMMITTER_EMAIL": "whattheport@localhost",
    ]

    static func run(_ arguments: [String], in directory: String, environment: [String: String] = [:]) -> Result {
        let result = runData(arguments, in: directory, environment: environment)
        return Result(status: result.status,
                      output: String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                      error: result.error)
    }

    static func required(_ arguments: [String], in directory: String, environment: [String: String] = [:]) throws -> String {
        let result = run(arguments, in: directory, environment: environment)
        guard result.status == 0 else { throw CloudError.gitFailed("git \(arguments.first ?? ""): \(result.error)") }
        return result.output
    }

    static func runData(_ arguments: [String], in directory: String, environment: [String: String] = [:]) -> (status: Int32, data: Data, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, Data(), error.localizedDescription) }
        // Read both pipes while the process runs so a large archive can't fill one and stall.
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorData = error.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
