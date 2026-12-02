import Foundation

/// What the cloud hand-over needs on this Mac, step by step, for the
/// checklist in Settings → Cloud. Each step says what's wrong in words that
/// tell the person what to do next.
struct CloudSetupStep: Identifiable, Equatable {
    enum State: Equatable { case ready, needed, checking, note }

    let id: String
    let title: String
    let detail: String
    let state: State
}

enum CloudSetup {
    /// What the Settings pane knows about the Vercel CLI.
    enum VercelCLI: Equatable { case checking, signedIn(String), signedOut, notInstalled }

    static func steps(provider: CloudProviderKind, vercelCLI: VercelCLI, hasProviderKey: Bool, hasClaudeToken: Bool,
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
                steps.append(.init(id: "provider", title: L10n.text("Vercel CLI"), detail: L10n.text("Run vercel login in a terminal."), state: .needed))
            case .notInstalled where hasProviderKey:
                steps.append(.init(id: "provider", title: L10n.text("Vercel"), detail: L10n.text("Using the access token below"), state: .ready))
            case .notInstalled:
                steps.append(.init(id: "provider", title: L10n.text("Vercel CLI"),
                                   detail: L10n.text("Not installed. Install it with npm i -g vercel, then run vercel login."), state: .needed))
            }
        case .boat:
            steps.append(.init(id: "provider", title: L10n.text("boat API key"),
                               detail: hasProviderKey ? L10n.text("Saved in the Keychain") : L10n.text("Add it under Provider below."),
                               state: hasProviderKey ? .ready : .needed))
        }
        steps.append(.init(id: "claude", title: L10n.text("Claude Code token"),
                           detail: hasClaudeToken ? L10n.text("Saved in the Keychain")
                                                  : L10n.text("Run claude setup-token in a terminal and paste the token below."),
                           state: hasClaudeToken ? .ready : .needed))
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

    /// A prompt for Claude Code that checks each step, fixes what it can and
    /// walks the person through the rest. Tokens never go through the chat:
    /// the conversation could be copied to the cloud later.
    static func agentPrompt(provider: CloudProviderKind) -> String {
        let account: String
        switch provider {
        case .vercel:
            account = """
            1. Vercel CLI. Run `vercel --version`. If it's missing, install it with `npm i -g vercel` (or `brew install vercel-cli` if there's no npm). Then run `vercel whoami`. If it isn't signed in, ask me to run `! vercel login` here and finish signing in in the browser, then check again. WhatThePort finds `vercel` through my login shell, so also check that `zsh -ilc 'command -v vercel'` prints its path.
            """
        case .boat:
            account = """
            1. boat API key. Check whether WhatThePort has one: `security find-generic-password -s dev.whattheport.cloud -a boat >/dev/null 2>&1 && echo saved || echo missing` (this doesn't print the key). If it's missing, ask me to create one at https://docs.boat.dev/api-keys and paste it into WhatThePort → Settings → Cloud → API key, then check again.
            """
        }
        return """
        Set up WhatThePort's cloud hand-over on this Mac. When it's set up and I close the lid, Claude Code sessions that are working move to a \(provider.name) in my own account and keep working while the Mac sleeps; opening the lid brings their work back. WhatThePort is the menu bar app at /Applications/WhatThePort.app, and its settings are in Settings → Cloud.

        Go through these steps in order. Check each one, fix what you can, and tell me exactly what to do for the steps only I can do. Never ask me to paste a token or key into this chat, and never print one.

        \(account)
        2. Claude Code token. Check whether WhatThePort has one: `security find-generic-password -s dev.whattheport.cloud -a claude >/dev/null 2>&1 && echo saved || echo missing` (this doesn't print the token). If it's missing, ask me to run `claude setup-token` in a separate terminal window (not with `!` here, so the token stays out of this conversation), sign in, and paste the token it prints into WhatThePort → Settings → Cloud → Claude Code → Token. Then check again.
        3. The switch. Run `defaults read com.whattheport.app cloud.enabled`: it should print 1 (an error means it's off). Then `defaults read com.whattheport.app cloud.provider`: it should print \(provider.rawValue) (an error means Vercel Sandbox, the default). If either is wrong, ask me to turn on "Move Claude Code to the cloud when the lid closes" and pick \(provider.name) under Cloud computer. Don't change them with `defaults write`: WhatThePort is running and won't notice.
        4. Ask me to click Test connection in Settings → Cloud and tell you what it says. Every row in the Setup list there should show two white dots.
        5. Finish with a short summary: what's ready, anything still missing, and how to try it: with no external display attached (otherwise the Mac stays awake with the lid shut), start Claude Code on something in a Git repository that takes a few minutes, then close the lid. A chime plays as the work leaves and again when it comes back after I open the lid.
        """
    }
}
