import AppKit

/// What the cloud hand-over needs on this Mac, step by step, for the
/// checklist in Settings → Cloud. Each step says what's wrong in words that
/// tell the person what to do next.
struct CloudSetupStep: Identifiable, Equatable {
    enum State: Equatable { case ready, needed, checking, note }

    /// A command that fixes the step, run in the person's terminal.
    enum Action: Equatable {
        case installVercel, signInToVercel, getClaudeToken

        var label: String {
            switch self {
            case .installVercel: return L10n.text("Install")
            case .signInToVercel: return L10n.text("Sign in")
            case .getClaudeToken: return L10n.text("Get token")
            }
        }
    }

    let id: String
    let title: String
    let detail: String
    let state: State
    var action: Action? = nil
}

enum CloudSetup {
    /// What the Settings pane knows about the Vercel CLI.
    enum VercelCLI: Equatable { case checking, signedIn(String), signedOut, notInstalled }

    /// Finds the CLI and asks who's signed in.
    static func checkVercelCLI(fresh: Bool = false) async -> VercelCLI {
        guard let cli = await Task.detached(operation: { WhatThePort.VercelCLI.find(fresh: fresh) }).value else { return .notInstalled }
        return (try? await cli.signedInUser()).flatMap { $0 }.map(VercelCLI.signedIn) ?? .signedOut
    }

    static func steps(provider: CloudProviderKind, vercelCLI: VercelCLI, hasProviderKey: Bool, claudeToken: ClaudeToken.State,
                      closingAngle: Int?, hasExternalDisplay: Bool) -> [CloudSetupStep] {
        var steps: [CloudSetupStep] = []
        switch provider {
        case .vercel:
            switch vercelCLI {
            case .checking:
                steps.append(.init(id: "provider", title: L10n.text("Vercel CLI"), detail: L10n.text("Checking…"), state: .checking))
            case .signedIn(let user):
                steps.append(.init(id: "provider", title: L10n.text("Vercel CLI"), detail: L10n.format("Signed in as %@", user), state: .ready))
            case .signedOut:
                steps.append(.init(id: "provider", title: L10n.text("Vercel CLI"), detail: L10n.text("Signed out. Sign in to your Vercel account."),
                                   state: .needed, action: .signInToVercel))
            case .notInstalled where hasProviderKey:
                steps.append(.init(id: "provider", title: L10n.text("Vercel"), detail: L10n.text("Using the access token below"), state: .ready))
            case .notInstalled:
                steps.append(.init(id: "provider", title: L10n.text("Vercel CLI"),
                                   detail: L10n.text("Not installed. Install it and sign in to your Vercel account."), state: .needed,
                                   action: .installVercel))
            }
        case .boat:
            steps.append(.init(id: "provider", title: L10n.text("boat API key"),
                               detail: hasProviderKey ? L10n.text("Saved in the Keychain") : L10n.text("Add it under Provider below."),
                               state: hasProviderKey ? .ready : .needed))
        }
        let tokenDetail: String
        switch claudeToken {
        case .ready: tokenDetail = L10n.text("Saved in the Keychain")
        case .missing: tokenDetail = L10n.text("Lets Claude use your subscription in the cloud. Get token signs you in from a terminal.")
        case .damaged: tokenDetail = L10n.text("The saved token is incomplete. Get token makes a new one.")
        case .rejected: tokenDetail = L10n.text("Claude Code didn't accept the saved token. Get token makes a new one.")
        }
        steps.append(.init(id: "claude", title: L10n.text("Claude Code token"), detail: tokenDetail,
                           state: claudeToken == .ready ? .ready : .needed, action: claudeToken == .ready ? nil : .getClaudeToken))
        if hasExternalDisplay {
            steps.append(.init(id: "lid", title: L10n.text("Lid"),
                               detail: L10n.text("An external display keeps the Mac awake with the lid shut, so nothing moves while one is attached."),
                               state: .note))
        } else {
            steps.append(.init(id: "lid", title: L10n.text("Lid"),
                               detail: closingAngle.map { L10n.format("Starts as the lid passes %d°", $0) } ?? L10n.text("Starts as the Mac goes to sleep"),
                               state: .ready))
        }
        return steps
    }

    // MARK: - Fixing a step from the terminal

    /// Opens the person's terminal on a script that fixes the step. The token
    /// script hands the token to this app's own binary through a pipe, so it
    /// never sits in a file, a command line or a chat.
    @MainActor
    static func run(_ action: CloudSetupStep.Action) {
        let app = Shell.quote(Bundle.main.executablePath ?? "/Applications/WhatThePort.app/Contents/MacOS/WhatThePort")
        let body: String
        switch action {
        case .installVercel:
            body = """
            echo "Installing the Vercel CLI for WhatThePort's cloud hand-over."
            if command -v npm >/dev/null; then npm install -g vercel
            elif command -v brew >/dev/null; then brew install vercel-cli
            else echo "Install Node.js from https://nodejs.org first, then click Install in WhatThePort again."; exit 1; fi
            vercel login && echo && echo "Done. WhatThePort will show you as signed in within a few seconds. You can close this window."
            """
        case .signInToVercel:
            body = """
            echo "Signing in to Vercel for WhatThePort's cloud hand-over."
            vercel login && echo && echo "Done. WhatThePort will show you as signed in within a few seconds. You can close this window."
            """
        case .getClaudeToken:
            // `claude setup-token` prints the token once you approve in the
            // browser. It runs inside `script`, which gives it a terminal and
            // keeps a private copy of what it prints, so the token can be
            // picked out and handed to the app with nothing to copy or paste.
            // A wide terminal keeps the token on one line. Lines are joined
            // only when it wrapped anyway, as joining could add the next
            // line's first word to the end of a whole token.
            body = """
            if ! command -v claude >/dev/null; then echo "Claude Code isn't installed. See https://claude.com/claude-code, then click Get token again."; exit 1; fi
            echo "WhatThePort needs a Claude Code token so Claude can keep working in the cloud."
            echo "Approve the sign-in in your browser. There's nothing to copy or paste."
            echo
            log=$(mktemp -t whattheport-token) && chmod 600 "$log"
            trap 'rm -f "$log"' EXIT INT TERM HUP
            columns=$(stty size </dev/tty 2>/dev/null | awk '{print $2}')
            stty cols 1000 </dev/tty 2>/dev/null
            script -q "$log" claude setup-token
            [ -n "$columns" ] && stty cols "$columns" </dev/tty 2>/dev/null
            token=$(tr -d '\\r' < "$log" | grep -ao 'sk-ant-oat[0-9A-Za-z_-]*' | tail -1)
            [ ${#token} -lt 100 ] && token=$(tr -d '\\r\\n' < "$log" | grep -ao 'sk-ant-oat[0-9A-Za-z_-]*' | tail -1)
            rm -f "$log"
            echo
            if [ -n "$token" ] && printf %s "$token" | \(app) --save-claude-token; then
              echo "Saved to WhatThePort. You can close this window."
            else
              echo "No token came back from claude setup-token. Click Get token in WhatThePort to try again."
            fi
            unset token
            """
        }
        let script = """
        #!/bin/zsh -l
        /bin/rm -f -- "$0"
        # Interactive shells read .zshrc, where many people add npm's or claude's folder to PATH.
        [ -f ~/.zshrc ] && source ~/.zshrc >/dev/null 2>&1
        clear
        \(body)
        """
        let unique = String(UUID().uuidString.prefix(8))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-cloud-setup-\(unique).command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            TerminalLauncher.run(script: url, in: NSHomeDirectory())
        } catch {
            NSSound.beep()
        }
    }

    /// `WhatThePort --save-claude-token`: reads a token from standard input
    /// and saves it where the app looks, then exits. Used by the Get token script.
    static func saveClaudeTokenFromStandardInput() -> Never {
        let data = (try? FileHandle.standardInput.read(upToCount: 4096)) ?? Data()
        let input = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isClaudeToken(input), CloudKeychain.save(input, for: .claude) else { exit(1) }
        exit(0)
    }

    static func isClaudeToken(_ value: String) -> Bool {
        value.hasPrefix("sk-ant-") && value.count > 20 && value.count <= 2048 && !value.contains(where: \.isWhitespace)
    }
}
