import Foundation

/// The bash scripts a hand-over runs on the cloud computer. They're plain
/// functions of their inputs so tests can check them without a machine.
///
/// The project goes to the same absolute path it has on the Mac, so the
/// conversation's earlier tool calls and file paths still point at real files.
/// Where `sudo` isn't allowed it falls back to `~/whattheport/<name>`.
enum CloudScripts {
    /// Everything a hand-over keeps in the cloud user's home.
    static let stateFolder = "$HOME/.whattheport"

    static func inbox(_ handover: String) -> String { "/tmp/whattheport-in-\(handover)" }
    static func outbox(_ handover: String) -> String { "/tmp/whattheport-out-\(handover)" }
    static func outArchive(_ handover: String) -> String { "/tmp/whattheport-out-\(handover).tgz" }

    /// Unpacks the project, makes a one-commit repository to diff against
    /// later, files the conversations where Claude Code looks for them, and
    /// installs Claude Code if the machine doesn't have it. Prints the
    /// project's path on its last line.
    static func setup(handover: String, root: String, branch: String?, sessions: [(id: String, subpath: String)]) -> String {
        let name = (root as NSString).lastPathComponent
        let inbox = inbox(handover)
        var lines = [
            "set -euo pipefail",
            "IN=\(shellQuote(inbox))",
            "P=\(shellQuote(root))",
            // Same path as on the Mac when possible. Never use a shallow path such as / or /Users.
            "if [ \"$(printf %s \"$P\" | tr -cd / | wc -c)\" -lt 3 ] || ! { [ -w \"$P\" ] || { sudo -n mkdir -p \"$P\" && sudo -n chown \"$(id -u):$(id -g)\" \"$P\"; } 2>/dev/null; }; then",
            "  P=\"$HOME/whattheport/\"\(shellQuote(name))",
            "fi",
            "mkdir -p \"$P\"",
            // Claude Code names project folders after the real path, without symlinks.
            "P=\"$(cd \"$P\" && pwd -P)\"",
            "find \"$P\" -mindepth 1 -maxdepth 1 -exec rm -rf {} +",
            "tar -xzf \"$IN/project.tar.gz\" -C \"$P\"",
            "cd \"$P\"",
            "rm -rf .git",
            "git init -q \(branch.map { "-b " + shellQuote($0) } ?? "")",
            "git add -A",
            "git -c user.name=WhatThePort -c user.email=whattheport@localhost commit -q --allow-empty --no-verify -m 'Hand-over from the Mac'",
            "git tag -f whattheport-base >/dev/null",
            "mkdir -p \(stateFolder) && chmod 700 \(stateFolder)",
            "mv \"$IN/token\" \(stateFolder)/token-\(handover) && chmod 600 \(stateFolder)/token-\(handover)",
        ]
        for session in sessions {
            let directory = session.subpath.isEmpty ? "$P" : "$P/" + session.subpath
            lines += [
                // One copy per conversation, or resuming by id can't tell which to use.
                "find \"$HOME/.claude/projects\" -name \(shellQuote(session.id + ".jsonl")) -delete 2>/dev/null || true",
                "F=$(printf %s \"\(directory)\" | sed 's/[^A-Za-z0-9]/-/g')",
                "mkdir -p \"$HOME/.claude/projects/$F\"",
                "cp -R \"$IN/claude/\(session.id).jsonl\" \"$HOME/.claude/projects/$F/\"",
                "[ -d \"$IN/claude/\(session.id)\" ] && cp -R \"$IN/claude/\(session.id)\" \"$HOME/.claude/projects/$F/\" || true",
            ]
        }
        lines += [
            "rm -rf \"$IN\"",
            "export PATH=\"$HOME/.local/bin:$PATH\"",
            "command -v claude >/dev/null || curl -fsSL https://claude.ai/install.sh | bash >/dev/null 2>&1",
            "command -v claude >/dev/null || { echo 'Claude Code could not be installed' >&2; exit 3; }",
            "echo \"$P\"",
        ]
        return lines.joined(separator: "\n")
    }

    /// Continues one conversation headless. Runs in the background until
    /// Claude finishes or the Mac calls it back.
    static func run(handover: String, session: String, directory: String) -> String {
        """
        export PATH="$HOME/.local/bin:$PATH"
        cd \(shellQuote(directory))
        unset ANTHROPIC_API_KEY
        export CLAUDE_CODE_OAUTH_TOKEN="$(cat \(stateFolder)/token-\(handover))"
        export IS_SANDBOX=1 CLAUDE_CODE_RESUME_INTERRUPTED_TURN=1
        # Started in the background without a terminal, Claude would inherit
        # Ctrl-C as ignored, and collect couldn't stop it gently.
        DEFAULT_INT=""
        env --default-signal=INT true 2>/dev/null && DEFAULT_INT="env --default-signal=INT"
        $DEFAULT_INT claude -p --resume \(shellQuote(session)) \(shellQuote(prompt)) \\
          --output-format stream-json --verbose --dangerously-skip-permissions \\
          > \(stateFolder)/\(session).log 2>&1 &
        # Collect stops Claude by this id. Matching command lines would also
        # match the collect script itself, which mentions the session.
        echo $! > \(stateFolder)/\(session).pid
        wait $!
        echo $? > \(stateFolder)/\(session).exit
        rm -f \(stateFolder)/\(session).pid
        """
    }

    /// What Claude reads first in the cloud.
    static let prompt = """
    The laptop lid closed, so WhatThePort moved this conversation and the project to a cloud computer, at the same path where it could. Ignored files such as .env and node_modules stayed on the Mac, so install dependencies if you need them. Carry on with the task you were working on. Don't commit, push or open pull requests: when the lid opens, your changes go back to the Mac as uncommitted changes.
    """

    /// Stops Claude, then packs the project's diff and the conversations into
    /// one archive and removes the token.
    static func collect(handover: String, project: String, sessions: [String]) -> String {
        let out = outbox(handover)
        var lines = [
            "set -uo pipefail",
            "OUT=\(shellQuote(out))",
            "rm -rf \"$OUT\" \(shellQuote(outArchive(handover))) && mkdir -p \"$OUT/claude\"",
        ]
        // Like Ctrl-C, so Claude closes its turn, then make sure.
        let pidFiles = sessions.map { "\(stateFolder)/\($0).pid" }.joined(separator: " ")
        lines += [
            "PIDS=$(cat \(pidFiles) 2>/dev/null || true)",
            "for P in $PIDS; do kill -INT \"$P\" 2>/dev/null || true; done",
            "for i in 1 2 3 4 5 6; do L=0; for P in $PIDS; do kill -0 \"$P\" 2>/dev/null && L=1; done; [ $L = 0 ] && break; sleep 0.5; done",
            "for P in $PIDS; do kill -KILL \"$P\" 2>/dev/null || true; done",
            "rm -f \(pidFiles)",
        ]
        lines += [
            "cd \(shellQuote(project)) && git add -A && git diff --cached --binary whattheport-base > \"$OUT/changes.patch\"",
        ]
        for session in sessions {
            lines += [
                "T=$(find \"$HOME/.claude/projects\" -name \(shellQuote(session + ".jsonl")) -print -quit)",
                "[ -n \"$T\" ] && cp \"$T\" \"$OUT/claude/\" && { [ -d \"${T%.jsonl}\" ] && cp -R \"${T%.jsonl}\" \"$OUT/claude/\" || true; }",
                // The Mac's copy is the real one from here on.
                "[ -n \"$T\" ] && rm -rf \"$T\" \"${T%.jsonl}\"",
            ]
        }
        lines += [
            "rm -f \(stateFolder)/token-\(handover)",
            "tar -czf \(shellQuote(outArchive(handover))) -C \"$OUT\" . && rm -rf \"$OUT\"",
        ]
        return lines.joined(separator: "\n")
    }
}

/// Brings a conversation's cloud turns into the Mac's copy of its transcript.
enum TranscriptMerge {
    /// The cloud's copy starts with every byte the Mac had at hand-over, then
    /// the turns Claude added. Only those are appended, so anything written on
    /// the Mac meanwhile stays. Returns how many bytes were added.
    @discardableResult
    static func merge(cloud: Data, originalBytes: Int, into local: URL) throws -> Int {
        guard cloud.count > originalBytes else { return 0 }
        var added = cloud.subdata(in: originalBytes..<cloud.count)
        let handle = try FileHandle(forUpdating: local)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data("\n".utf8) { added.insert(UInt8(ascii: "\n"), at: 0) }
        }
        try handle.write(contentsOf: added)
        return added.count
    }

    /// Copies files the cloud added to the session's folder (subagent
    /// transcripts, saved tool output) without replacing any on the Mac.
    static func mergeFolder(from cloud: URL, into local: URL) throws {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(at: cloud, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for case let file as URL in enumerator {
            let relative = String(file.path.dropFirst(cloud.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let target = local.appendingPathComponent(relative)
            if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
            } else if !manager.fileExists(atPath: target.path) {
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: file, to: target)
            }
        }
    }
}
