import Foundation

/// The bash scripts a hand-over runs on the cloud computer. They're plain
/// functions of their inputs so tests can check them without a machine.
///
/// The project goes to the same absolute path it has on the Mac, so the
/// conversation's earlier tool calls and file paths still point at real files.
/// Where `sudo` isn't allowed it falls back to `~/whattheport/<that path>`, so
/// two projects with the same folder name never share one.
enum CloudScripts {
    /// Everything a hand-over keeps in the cloud user's home.
    static let stateFolder = "$HOME/.whattheport"

    /// Default budget cap for unattended cloud runs so a loop cannot burn
    /// unbounded tokens while the lid is closed.
    static let defaultMaxBudgetUSD = 10

    static func inbox(_ handover: String) -> String { "/tmp/whattheport-in-\(handover)" }
    static func outbox(_ handover: String) -> String { "/tmp/whattheport-out-\(handover)" }
    static func outArchive(_ handover: String) -> String { "/tmp/whattheport-out-\(handover).tgz" }

    /// Unpacks the project, makes a one-commit repository to diff against
    /// later, files the conversations where Claude Code looks for them, and
    /// installs Claude Code if the machine doesn't have it. Prints the
    /// project's path on its last line.
    static func setup(handover: String, root: String, branch: String?, sessions: [(id: String, subpath: String)]) -> String {
        let inbox = inbox(handover)
        let quotedHandover = Shell.quote(handover)
        var lines = [
            "set -euo pipefail",
            "IN=\(Shell.quote(inbox))",
            "trap 'rm -rf \"$IN\"' EXIT",
            "P=\(Shell.quote(root))",
            // Install Claude Code before unpacking secrets onto disk if missing.
            "export PATH=\"$HOME/.local/bin:$PATH\"",
            "command -v claude >/dev/null || curl -fsSL https://claude.ai/install.sh | bash >/dev/null 2>&1",
            "command -v claude >/dev/null || { echo 'Claude Code could not be installed' >&2; exit 3; }",
            // Same path as on the Mac when possible. Never use a shallow path such as / or /Users.
            "if [ \"$(printf %s \"$P\" | tr -cd / | wc -c)\" -lt 3 ] || ! { [ -w \"$P\" ] || { sudo -n mkdir -p \"$P\" && sudo -n chown \"$(id -u):$(id -g)\" \"$P\"; } 2>/dev/null; }; then",
            "  P=\"$HOME/whattheport/\"\(Shell.quote(String(root.drop { $0 == "/" })))",
            "fi",
            "mkdir -p \"$P\"",
            // Claude Code names project folders after the real path, without symlinks.
            "P=\"$(cd \"$P\" && pwd -P)\"",
            // Re-verify real path depth after resolving symlinks before deleting anything inside it.
            "if [ \"$(printf %s \"$P\" | tr -cd / | wc -c)\" -lt 3 ]; then echo 'Refusing to unpack into shallow path' >&2; exit 4; fi",
            "find \"$P\" -mindepth 1 -maxdepth 1 -exec rm -rf {} +",
            "tar -xzf \"$IN/project.tar.gz\" -C \"$P\"",
            "cd \"$P\"",
            "rm -rf .git",
            "git init -q \(branch.map { "-b " + Shell.quote($0) } ?? "")",
            "git add -A",
            "git -c user.name=WhatThePort -c user.email=whattheport@localhost commit -q --allow-empty --no-verify -m 'Hand-over from the Mac'",
            "git tag -f whattheport-base >/dev/null",
            "mkdir -p \(stateFolder) && chmod 700 \(stateFolder)",
        ]
        for session in sessions where Shell.isSafeSessionID(session.id) {
            let quotedID = Shell.quote(session.id)
            let dirExpr = session.subpath.isEmpty ? "\"$P\"" : "\"$P/\"\(Shell.quote(session.subpath))"
            lines += [
                // Each session gets its own token file so `run` can delete it immediately upon launch.
                "cp \"$IN/token\" \"\(stateFolder)/token-\"\(quotedHandover)\"-\"\(quotedID) && chmod 600 \"\(stateFolder)/token-\"\(quotedHandover)\"-\"\(quotedID)",
                // One copy per conversation, or resuming by id can't tell which to use.
                "find \"$HOME/.claude/projects\" -name \(Shell.quote(session.id + ".jsonl")) -delete 2>/dev/null || true",
                "F=$(printf %s \(dirExpr) | sed 's/[^A-Za-z0-9]/-/g')",
                "mkdir -p \"$HOME/.claude/projects/$F\"",
                "cp -R \"$IN/claude/\"\(quotedID)\".jsonl\" \"$HOME/.claude/projects/$F/\"",
                // Forget how an earlier run of this session ended.
                "rm -f \(stateFiles(session.id, ["pid", "exit", "log"])) && touch \(stateFiles(session.id, ["starting"]))",
                "[ -d \"$IN/claude/\"\(quotedID) ] && cp -R \"$IN/claude/\"\(quotedID) \"$HOME/.claude/projects/$F/\" || true",
            ]
        }
        lines += [
            "rm -rf \"$IN\"",
            "echo \"$P\"",
        ]
        return lines.joined(separator: "\n")
    }

    /// A session's files in the state folder, quoted for the shell.
    private static func stateFiles(_ session: String, _ extensions: [String]) -> String {
        extensions.map { "\"\(stateFolder)/\"\(Shell.quote(session + "." + $0))" }.joined(separator: " ")
    }

    /// Continues one conversation headless. Runs in the background until
    /// Claude finishes, hits its budget guardrail, or the Mac calls it back.
    static func run(handover: String, session: String, directory: String, byHand: Bool = false,
                    maxBudgetUSD: Int = defaultMaxBudgetUSD) -> String {
        let quotedHandover = Shell.quote(handover)
        let quotedSession = Shell.quote(session)
        return """
        export PATH="$HOME/.local/bin:$PATH"
        cd \(Shell.quote(directory))
        unset ANTHROPIC_API_KEY
        TOKEN_FILE="\(stateFolder)/token-"\(quotedHandover)"-"\(quotedSession)
        export CLAUDE_CODE_OAUTH_TOKEN="$(cat "$TOKEN_FILE")"
        rm -f "$TOKEN_FILE"
        export IS_SANDBOX=1 CLAUDE_CODE_RESUME_INTERRUPTED_TURN=1
        # Started in the background without a terminal, Claude would inherit
        # Ctrl-C as ignored, and collect couldn't stop it gently.
        DEFAULT_INT=""
        env --default-signal=INT true 2>/dev/null && DEFAULT_INT="env --default-signal=INT"
        $DEFAULT_INT claude -p --resume \(quotedSession) \(Shell.quote(prompt(byHand: byHand))) \\
          --max-budget-usd \(max(maxBudgetUSD, 1)) \\
          --output-format stream-json --verbose --dangerously-skip-permissions \\
          > "\(stateFolder)/"\(quotedSession)".log" 2>&1 &
        # Collect stops Claude by this id. Matching command lines would also
        # match the collect script itself, which mentions the session.
        echo $! > "\(stateFolder)/"\(quotedSession)".pid"
        rm -f "\(stateFolder)/"\(quotedSession)".starting"
        wait $!
        echo $? > "\(stateFolder)/"\(quotedSession)".exit"
        rm -f "\(stateFolder)/"\(quotedSession)".pid"
        """
    }

    /// What Claude reads first in the cloud.
    static func prompt(byHand: Bool) -> String {
        """
        \(byHand ? "I asked WhatThePort to move" : "The laptop lid closed, so WhatThePort moved") this conversation and the project to a cloud computer, at the same path where it could. Ignored files such as .env and node_modules stayed on the Mac, so install dependencies if you need them. Carry on with the task you were working on. Don't commit, push or open pull requests: when \(byHand ? "I bring this conversation back" : "the lid opens"), your changes go back to the Mac as uncommitted changes.
        """
    }

    /// Bash `is_claude <pid>`: whether the process is running and is Claude. A
    /// machine that shut down under Claude leaves its process id behind, and
    /// after a restart that id can be anything, even the script that's asking.
    /// So this looks at the program and its first arguments, not the whole
    /// command line, where a script's own text would match.
    private static let isClaude = """
    is_claude() {
      kill -0 "$1" 2>/dev/null || return 1
      for W in $( { tr '\\0' '\\n' < "/proc/$1/cmdline" || ps -o args= -p "$1" | tr ' ' '\\n'; } 2>/dev/null | head -n 3 ); do
        case "${W##*/}" in claude*) return 0;; esac
      done
      return 1
    }
    """

    /// Sets `PIDS` to the sessions' Claude processes that are still running.
    private static func findClaude(_ sessions: [String]) -> [String] {
        [isClaude,
         "PIDS=$(for F in \(sessions.map { stateFiles($0, ["pid"]) }.joined(separator: " ")); do P=$(cat \"$F\" 2>/dev/null || true); if [ -n \"$P\" ] && is_claude \"$P\"; then echo \"$P\"; fi; done)"]
    }

    /// Prints `<session> working`, `<session> finished` or `<session> stopped`
    /// for each session. Stopped without an exit code means the machine shut
    /// down under Claude.
    static func progress(sessions: [String]) -> String {
        let ids = sessions.filter(Shell.isSafeSessionID).map(Shell.quote).joined(separator: " ")
        return """
        \(isClaude)
        state() {
          P=$(cat "$1.pid" 2>/dev/null)
          if [ -n "$P" ] && is_claude "$P"; then echo working; return; fi
          if [ -f "$1.exit" ]; then
            if [ "$(cat "$1.exit")" = 0 ]; then echo finished; else echo stopped; fi
          elif [ -n "$(find "$1.starting" -mmin -2 2>/dev/null)" ]; then echo working
          else echo gone; fi
        }
        for S in \(ids); do
          R=$(state "\(stateFolder)/$S")
          # Claude may have exited a moment ago, with its exit code about to be written.
          if [ "$R" = gone ]; then sleep 1; R=$(state "\(stateFolder)/$S"); fi
          if [ "$R" = gone ]; then R=stopped; fi
          echo "$S $R"
        done
        """
    }

    /// Stops Claude, deletes the OAuth token immediately, and packs the project's
    /// diff and conversations into one archive. Remote transcripts stay until
    /// `cleanup` runs after the Mac confirms download and apply, so retries never
    /// lose conversation history.
    static func collect(handover: String, project: String, sessions: [String]) -> String {
        let safeSessions = sessions.filter(Shell.isSafeSessionID)
        let out = outbox(handover)
        let quotedHandover = Shell.quote(handover)
        var lines = [
            "set -euo pipefail",
            "OUT=\(Shell.quote(out))",
            "rm -rf \"$OUT\" \(Shell.quote(outArchive(handover))) && mkdir -p \"$OUT/claude\"",
        ]
        // Like Ctrl-C, so Claude closes its turn, then make sure.
        if !safeSessions.isEmpty {
            let pidFiles = safeSessions.map { "\"\(stateFolder)/\"\(Shell.quote($0 + ".pid"))" }.joined(separator: " ")
            lines += findClaude(safeSessions) + [
                "for P in $PIDS; do kill -INT \"$P\" 2>/dev/null || true; done",
                "for i in 1 2 3 4 5 6; do L=0; for P in $PIDS; do kill -0 \"$P\" 2>/dev/null && L=1; done; [ $L = 0 ] && break; sleep 0.5; done",
                "for P in $PIDS; do kill -KILL \"$P\" 2>/dev/null || true; done",
                "rm -f \(pidFiles)",
            ]
        }
        // Delete any remaining token files as soon as Claude is stopped, even if later steps fail.
        lines += [
            "rm -f \"\(stateFolder)/token-\"\(quotedHandover) \"\(stateFolder)/token-\"\(quotedHandover)-*",
            "cd \(Shell.quote(project))",
            "git add -A",
            // A repository inside this one that moved too comes home on its own.
            "git diff --cached --binary --ignore-submodules=all whattheport-base > \"$OUT/changes.patch\"",
        ]
        for session in safeSessions {
            lines += [
                "T=$(find \"$HOME/.claude/projects\" -name \(Shell.quote(session + ".jsonl")) -print -quit 2>/dev/null || true)",
                "if [ -n \"$T\" ]; then cp \"$T\" \"$OUT/claude/\"; if [ -d \"${T%.jsonl}\" ]; then cp -R \"${T%.jsonl}\" \"$OUT/claude/\"; fi; fi",
            ]
        }
        lines += [
            "tar -czf \(Shell.quote(outArchive(handover))) -C \"$OUT\" . && rm -rf \"$OUT\"",
        ]
        return lines.joined(separator: "\n")
    }

    /// Removes the remote OAuth token, staging archives, and remote session
    /// transcripts after the Mac has safely saved them (or when discarding/failing).
    static func cleanup(handover: String, sessions: [String]) -> String {
        let safeSessions = sessions.filter(Shell.isSafeSessionID)
        let quotedHandover = Shell.quote(handover)
        var lines = [
            "set -uo pipefail",
            "rm -rf \(Shell.quote(inbox(handover))) \(Shell.quote(outbox(handover))) \(Shell.quote(outArchive(handover)))",
            "rm -f \"\(stateFolder)/token-\"\(quotedHandover) \"\(stateFolder)/token-\"\(quotedHandover)-*",
        ]
        if !safeSessions.isEmpty {
            let pidFiles = safeSessions.map { "\"\(stateFolder)/\"\(Shell.quote($0 + ".pid"))" }.joined(separator: " ")
            lines += findClaude(safeSessions) + [
                "for P in $PIDS; do kill -TERM \"$P\" 2>/dev/null || true; done",
                "for P in $PIDS; do kill -KILL \"$P\" 2>/dev/null || true; done",
                "rm -f \(pidFiles)",
            ]
            for session in safeSessions {
                lines += [
                    // The log repeats the conversation.
                    "rm -f \(stateFiles(session, ["log", "exit", "starting"]))",
                    "T=$(find \"$HOME/.claude/projects\" -name \(Shell.quote(session + ".jsonl")) -print -quit 2>/dev/null || true)",
                    "[ -n \"$T\" ] && rm -rf \"$T\" \"${T%.jsonl}\" || true",
                ]
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Brings a conversation's cloud turns into the Mac's copy of its transcript.
enum TranscriptMerge {
    /// The cloud's copy starts with every byte the Mac had at hand-over, then
    /// the turns Claude added. Only those are appended, so anything written on
    /// the Mac meanwhile stays. Guards against mid-line slicing if the remote
    /// file was compacted or rewritten. Returns how many bytes were added.
    @discardableResult
    static func merge(cloud: Data, originalBytes: Int, into local: URL) throws -> Int {
        guard originalBytes >= 0, cloud.count > originalBytes else { return 0 }
        // Verify originalBytes lands on a line boundary (or start of file). If
        // Claude compacted/rewrote the file, snap forward to the next newline so
        // we never split a UTF-8 sequence or JSON object in half.
        var start = originalBytes
        if start > 0 && cloud[start - 1] != UInt8(ascii: "\n") {
            guard let nextNewline = cloud[start...].firstIndex(of: UInt8(ascii: "\n")) else { return 0 }
            start = cloud.index(after: nextNewline)
            guard start < cloud.count else { return 0 }
        }
        var added = cloud.subdata(in: start..<cloud.count)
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
    /// transcripts, saved tool output) without replacing any on the Mac and
    /// without copying symbolic links from the remote machine.
    static func mergeFolder(from cloud: URL, into local: URL) throws {
        let manager = FileManager.default
        let resolvedCloud = cloud.resolvingSymlinksInPath()
        let resolvedLocal = local.resolvingSymlinksInPath()
        let rootPrefix = resolvedCloud.path.hasSuffix("/") ? resolvedCloud.path : resolvedCloud.path + "/"
        guard let enumerator = manager.enumerator(
            at: resolvedCloud,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else { return }
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            let filePath = file.resolvingSymlinksInPath().path
            guard filePath.hasPrefix(rootPrefix) else { continue }
            let relative = String(filePath.dropFirst(rootPrefix.count))
            guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else { continue }
            let target = resolvedLocal.appendingPathComponent(relative)
            if values?.isDirectory == true {
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
            } else if !manager.fileExists(atPath: target.path) {
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: file, to: target)
            }
        }
    }
}
