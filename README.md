# WhatThePort

**Every dev server on your Mac, in the menu bar.**

What it is, what branch it’s on, which agent started it, and what it’s costing you. Stop the ones you forgot about in one click.

[**Download for macOS**](https://whattheport.dev/WhatThePort.dmg) · [Try the interactive demo](https://whattheport.dev) · [Guides](https://whattheport.dev/guides) · [Build from source](#building)

Free and open source · macOS 14 or later · No account

[![WhatThePort marketing demo showing the server list, ports, branches, memory use, and CPU in a Mac menu bar popover](docs/images/servers.jpg)](https://whattheport.dev)

## Know what’s running

WhatThePort is a native Swift app that lives in your menu bar, with no Dock icon. Press **⌥⌘P** to see your local development servers: project names, ports, git branches, uptime, and resource use. Open a server in your browser, inspect its processes, or pause, stop and restart it without hunting through terminals.

### Knows which agent started it

Servers launched by Claude Code, Codex, Conductor, or [Pane](https://runpane.com) link back to the session that started them, and the port shimmers while a Claude Code or Codex agent is working. Pick up the conversation, jump to the Pane terminal, check the branch and how much disk its Conductor or Pane workspace takes, or open a Vercel preview. Optional pull request links use the GitHub CLI you’re already signed in to.

![Marketing demo of a server’s detail view with its agent session, git branch, memory and CPU charts, and preview link](docs/images/sessions.jpg)

### Notices before your fans do

When a server passes the default 2 GB memory threshold or grows more than 500 MB in ten minutes, WhatThePort turns its menu bar amber and sends a notification. Growth has to hold for 30 seconds, so a build step that spikes and exits doesn’t count. Port colors stay consistent, while amber memory readings flag servers needing attention. Ten minutes of memory and CPU history show what’s happening across the server’s own process tree. Adjust thresholds and snooze alerts in Settings.

![Marketing demo showing a rising memory chart and the amber alert threshold for a development server](docs/images/leaks.jpg)

### Stops the ones you forgot

**Clean up** adds checkboxes to the server list and preselects servers from deleted worktrees or idle for hours. Tick the ones to go and WhatThePort stops each server’s own process tree. Database processes such as Postgres and Redis are protected by default.

Choose **Off**, **Ask**, or **Automatic** cleanup in Settings. Fast-growing servers are never stopped automatically.

![Marketing demo of Clean up with idle and deleted-worktree servers selected for removal](docs/images/clean-up.jpg)

*Screenshots from the [marketing site’s interactive demo](https://whattheport.dev), using sample server data.*

## Get started

1. [Download WhatThePort](https://whattheport.dev/WhatThePort.dmg) and open it.
2. Drag **WhatThePort** onto the **Applications** shortcut beside it, then open it from Applications.
3. Start a development server, then click the dot grid in your menu bar or press **⌥⌘P**.

The prebuilt download is for **Apple Silicon Macs running macOS 14 or later**. To compile the app yourself, you’ll also need **Swift 5.9+**.

## Features

- **Every dev server at a glance** - Port, project, git branch, uptime and memory for each server, with stable port colors and a whole-Mac memory bar for servers, other apps, and free RAM
- **Knows what started it** - Links servers to the Claude Code, Codex, Conductor or Pane session that launched them, and shows how much disk each Conductor or Pane workspace takes
- **Resource charts** - 10 minutes of memory and CPU history per server, summed across its own process tree
- **Leak detection** - Servers over 2 GB, or growing fast, turn amber in the list and the menu bar
- **Clean up** - Find servers from deleted worktrees or that have gone idle, and stop them in bulk
- **Stop and restart** - Stops the server’s own process tree; restart reruns the original command in the same folder
- **Containers** - Ports published by Docker Desktop, OrbStack, Colima, Rancher Desktop and Kiri containers are grouped below native servers, one group per compose project, with each service’s icon, the compose folder’s branch and the container’s memory and CPU. Stop, restart and pause go to the container, never to the runtime
- **Alerts** - Notifications with Details, Stop and Snooze when a server passes your memory threshold or grows fast
- **Automatic clean up (optional)** - Off, Ask or Automatic; fast-growing servers are never stopped automatically
- **Cloud hand-over (optional)** - Close the lid and Claude Code sessions working in a terminal or in Conductor move to a cloud computer in your own Vercel Sandbox or boat account, keep working while the Mac sleeps, and come back when you open it. Claude keeps working on the Mac while its project copies and only stops to switch over, so a project too large to copy before the Mac sleeps stays where it was. When work is back, a notification and a card in the popover show what Claude last said and how many files changed. Terminal sessions reopen with a message telling Claude to carry on, or to sum up what it did if it had finished; for a Conductor session, click to copy that message and open the chat, then paste it (Conductor's chat doesn't show the cloud's turns). Changes land as uncommitted changes, or on a `wtp/cloud-…` branch if you edited the project meanwhile. You don't have to close the lid: once the cloud is set up, **Cloud** in the popover's footer lists the projects Claude is working in, with a button to move each one. What's in the cloud gets its own rows below your servers, showing whether Claude has finished, with a button to bring it back. Work you move yourself stays in the cloud until you bring it back
- **Previews and pull requests (optional)** - A Vercel preview button and the branch's pull request, via the GitHub CLI you're already signed in to
- **Automatic updates** - Signed updates download in the background. A notification offers to restart and install one straight away; otherwise it installs when your Mac is next idle or locked, or when you quit. Urgent fixes install within minutes of being found. Controls and manual checks are in Settings → About
- **Global shortcut** - ⌥⌘P opens the popover
- **Terminal UI** - `wtp` shows the same servers, details and Clean up in your terminal
- **Light and dark mode** - Follows your Mac’s appearance, with matching port numbers and colon colors

## Usage

WhatThePort lives in the menu bar as a small dot grid. Click it to see every server:

- Hover a row to open it in the browser or stop it
- Click a row for details: session, branch, folder, command, charts and processes
- Click **Clean up** to tick the servers you want gone and stop them together

Right-click the dot grid to open a server in the browser, open Settings, check for updates, send feedback or quit.

Can't see the dot grid? The menu bar hides icons that don't fit: click » at its edge on macOS 27, or check **System Settings → Menu Bar**. Opening WhatThePort again from Finder or Spotlight shows the popover, or Settings when the icon is hidden.

### In the terminal

`wtp` opens the same server list in your terminal, using the app's scanner and settings. Onboarding offers to install it, or click **Install…** in **Settings → General → Terminal**. That links `/usr/local/bin/wtp` to the app, asking for your password if the folder needs it, and keeps working through updates. To link it yourself:

```bash
sudo mkdir -p /usr/local/bin
sudo ln -sf /Applications/WhatThePort.app/Contents/MacOS/WhatThePort /usr/local/bin/wtp
```

- `↑` `↓` to select, `⏎` for details, `space` for an Actions menu (open, restart, stop, resume the agent session, editor, copy), `c` for Clean up, `?` for every key
- Every action also has its own key, such as `o` to open, `r` to restart and `s` to stop; in details, `i` shows more info and `p` shows processes
- Click rows and scroll with the mouse
- `wtp list` prints the servers and exits; `wtp list --json` prints them as JSON for scripts and agents

`wtp` follows your terminal's colors and leaves notifications and automatic clean up to the menu bar app. Memory and CPU charts fill in while it runs. From source, run `swift run WhatThePort --tui`.

To check the UI without the menu bar, `WhatThePort --snapshot <dir>` renders each view with live data to PNG.
Add `--appearance light` or `--appearance dark` to check a specific appearance without changing your Mac’s settings.

To render the onboarding loading, success, missing-tool, and approval states without changing macOS permissions or login items, run `WhatThePort --snapshot-onboarding <dir>`.

### Interface language

The native app supports **English, German, French, Spanish, Simplified Chinese, Hebrew, Japanese and Ukrainian**. Choose your language on the first onboarding screen or in **Settings → General → Language**. Changes apply immediately. System default follows your Mac’s preferred languages, falling back to English. Hebrew uses a right-to-left layout.

`wtp language` shows the app preference; `wtp language ja` sets it and `wtp language system` restores the system default. The terminal’s `?` screen also shows App language. The TUI, command help and JSON remain English, and project names, paths and commands stay unchanged.

[Preview all eight languages](https://whattheport.dev/#translations) or read [Localization](LOCALIZATION.md) for translation and build details.

![Native onboarding in Japanese: the language picker on the first step, with a preview of Servers rows](docs/images/onboarding-ja.png)

### Settings

Open Settings from the gear in the popover (⌘,):

- **General** - Language, launch at login, menu bar icon style, editor, global shortcut, the `wtp` terminal command, scan interval, anonymous usage sharing
- **Alerts** - Memory threshold, leak warnings, snooze length, start/stop notifications
- **Clean up** - Off / Ask / Automatic, what counts as idle or stale, protected processes, force-quit delay
- **Ports & processes** - Port range and which processes count as dev servers
- **Integrations** - Claude Code, Codex, Conductor and Pane session links, workspace disk usage in the list, branch names and prefixes, containers, Vercel previews and pull requests
- **Cloud** - Move Claude Code to the cloud when the lid closes: a Setup list showing what's ready and what's missing, with buttons that open your terminal to install or sign in to the Vercel CLI and to get a Claude Code token (you only approve the sign-in in your browser); Try it, which shows the lid's angle live, sets the angle the hand-over starts at and rehearses closing the lid without moving anything; the provider (Vercel Sandbox by default, through the Vercel CLI you're signed in to or a token on Macs without it, or boat, with its API key), a Claude Code token from `claude setup-token` (Get token runs it for you), whether to start as the lid closes (at 45° by default), whether to play a chime as the work leaves and comes back (a trackpad you're touching taps too), and Move to cloud, which moves everything that's working right now
- **About** - Version, update controls, bug reports or feature requests as GitHub issues with your app and macOS versions filled in, a tip jar and a share link. Once a month, a notification asks for a tip or a share. Tipping turns it off, and so does **Monthly tip reminder**.

## How It Works

WhatThePort reads listening TCP sockets with `lsof`, then inspects each server's process tree directly through `libproc` and `sysctl`: memory footprint, CPU time, working directory, arguments and environment. From the working directory it finds the project manifest, framework and git branch. Session links come from environment variables that Claude Code and Conductor pass to the commands they run, and from Codex's session files. Whether an agent is working comes from Claude Code's session status files in `~/.claude/sessions` and the open task in Codex's session log. It rescans every 2 seconds. In monorepos, sibling servers stay separate from their shared task runner. When one process serves several ports, each row shows its server’s usage; totals count each process once, and the memory bar divides shared usage between those ports. Stopping or restarting that process affects all ports it serves.

Container runtimes publish container ports from their own helper process. When a helper holds a port, WhatThePort asks that runtime’s local Docker Engine socket which container owns it, and follows the engine’s events and stats in the background while it does. A container row never counts or stops the helper; stop and restart work like `docker stop` and `docker restart`. Clean up only lists a container when it leaks, since its traffic can stay inside the compose network, and database images are protected.

## Privacy

There's no account and no analytics SDK. Everything the app shows comes from your Mac and stays there. It only goes online to:

- **Check for updates** - The app fetches the update feed from whattheport.dev every 4 hours, and once more after it updates itself. You can turn it off in **Settings → About → Updates**.
- **Share anonymous usage** - Once a day, the app requests `whattheport.dev/usage/<feature>` for each feature you used, such as `/usage/stop` or `/usage/clean-up`, plus `/usage/active` to say it ran. That's the whole report: no body, cookies or identifier, and nothing about your servers, projects, files or Mac. The app's user agent is just `WhatThePort/<version>`. The site only counts these requests. Like any web request, the host (Vercel) sees the connection's IP address in its standard logs; the counts don't use it. Onboarding asks before anything is sent, and you can turn it off in **Settings → General → Privacy**. See [`Usage.swift`](WhatThePort/Sources/WhatThePort/Engine/Usage.swift) for the full list.
- **Look up previews and pull requests (off by default)** - Uses the GitHub CLI you're already signed in to.
- **Cloud hand-over (off by default)** - When you turn it on and close the lid, or press **Move to cloud**, the project of each Claude Code session working in a terminal or in Conductor (its tracked and untracked files, never ignored ones such as `.env` or `node_modules`), the session's conversation and your Claude Code token go to a cloud computer in **your own** Vercel or boat account, using the Vercel CLI you're signed in to or the key you entered. WhatThePort has no server in between. The token is deleted from the cloud computer when the work comes back, and the computer is stopped. While work is in the cloud, WhatThePort asks that computer every couple of minutes whether Claude is still working, and stops it once everything there has finished; your work waits on its disk. Keys and the token are kept in your Keychain. See [`CloudHandover.swift`](WhatThePort/Sources/WhatThePort/Engine/Cloud/CloudHandover.swift).

The website uses cookieless [Vercel Web Analytics](https://vercel.com/docs/analytics) to count visits and download clicks.

## Building

```bash
cd WhatThePort
swift build
```

To build the app bundle:

```bash
./build-app.sh
open .build/WhatThePort.app
```

For updater-enabled releases, see [Automatic updates and release setup](WhatThePort/UPDATES.md). The release script packages the app as a notarized disk image and generates a signed update feed for the website.

To package a local build as the download's disk image, run `./make-dmg.sh` after `./build-app.sh`.

## Automatic deployment

Every push to `main`, including a merged pull request, runs
[Deploy site and release app](.github/workflows/deploy.yml), which builds the
Next.js site and deploys it to production on Vercel with the published app copied
over from production. Installed copies have to restart to update, so the app
releases at most once a day: a daily run at 05:23 UTC, with a retry at 08:23, releases a
new version only if the app's code changed since the last release
([`scripts/plan-release.mjs`](scripts/plan-release.mjs)). To release one
straight away, run the workflow with **Release a new app version now** checked. For a
security fix, check **Release now and mark it urgent** instead: copies that find it
install it within minutes ([Urgent releases](WhatThePort/UPDATES.md#urgent-releases)).

A release builds the Apple Silicon Mac app on macOS, verifies its signature, and packages it as
`WhatThePort.dmg` ([`build-app.yml`](.github/workflows/build-app.yml), [`make-dmg.sh`](WhatThePort/make-dmg.sh)): the app beside an
Applications shortcut, on a background designed in Paper
([`WhatThePort/dmg/`](WhatThePort/dmg)). A Linux job then puts that artifact at `public/WhatThePort.dmg`
and deploys it with the site. If GitHub has no Apple Silicon runner
free within 15 minutes, an Intel one builds the same app. A failed app or site
build stops deployment.

The download is never checked in, so the site always serves the latest release.
Production builds fail unless `public/WhatThePort.dmg` is a disk image and
`public/release.json` and any update feed are for the same build ([`scripts/check-download.mjs`](scripts/check-download.mjs)). Local dev
and preview deployments don't have the file, so they redirect downloads to
production.

Configure these GitHub Actions **repository secrets** under
**Settings → Secrets and variables → Actions** before merging this workflow:

- `VERCEL_TOKEN`: a Vercel access token with access to the production project.
- `VERCEL_ORG_ID`: the production project's `orgId` from `.vercel/project.json`.
- `VERCEL_PROJECT_ID`: its `projectId` from `.vercel/project.json`.

Run `vercel link` locally to obtain the project IDs. Keep tokens and the generated
`.vercel` directory out of Git.

The app's tip jar opens `whattheport.dev/tip`, which redirects to the `TIP_URL`
environment variable, so the payment page can change without an app update. Create
a Stripe [Payment Link](https://dashboard.stripe.com/payment-links) and set its
type to **Customers choose what to pay** (not a product price), then add it to the Vercel project's production
environment with `vercel env add TIP_URL production`. Production builds fail
without it ([`scripts/check-tip.mjs`](scripts/check-tip.mjs)); local dev and
previews redirect `/tip` to production.

Under the Payment Link's **After payment**, choose **Don't show confirmation page**
and redirect to `https://whattheport.dev/thanks`. That page opens
`whattheport://tipped`, which turns off the app's monthly tip reminder.

`vercel.json` disables Vercel's automatic Git deployments for `main`, so only this
workflow publishes production, always with the latest app release. Other branches retain
Vercel's normal preview deployments. To retry production,
use **Actions → Deploy site and release app → Run workflow** with `main`
selected. Production runs are serialized; GitHub may replace a pending run with
a newer one when several merges arrive during an active deployment. If that
replaces both the daily release and its retry, the app waits for the next day's,
unless you release it by hand. A pending release started by hand can be replaced
the same way, so check that it ran.

App releases are signed with Developer ID, notarized, and published with a signed
Sparkle feed under `/updates/`. If any signing secret is missing, the release stops.
See
[Release from GitHub Actions](WhatThePort/UPDATES.md#release-from-github-actions).

## About

Made by [Tomjohn](https://www.tomjohn.design/?utm_source=github). Explore the [interactive demo](https://whattheport.dev), read the [guides](https://whattheport.dev/guides) to ports, dev servers and coding agents on macOS, or browse the source to see how it works. Agents can read the site as Markdown from [`/llms.txt`](https://whattheport.dev/llms.txt). If WhatThePort saves you time, [buy me a coffee](https://whattheport.dev/tip).

## License

[MIT](LICENSE)
