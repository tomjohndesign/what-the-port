# WhatThePort

> Every dev server on your Mac, in the menu bar. WhatThePort is a free, open-source macOS menu bar app that shows what’s running on localhost: each dev server’s port, project, git branch, uptime, memory and CPU, and the Claude Code, Codex, Conductor or Pane session that started it. Stop the ones you forgot about in one click.

- Website and interactive demo: https://whattheport.dev
- Download (Apple Silicon, macOS 14 or later): https://whattheport.dev/WhatThePort.dmg
- Source code (MIT): https://github.com/tomjohndesign/what-the-port
- Guides: https://whattheport.dev/guides
- Price: free. No account.
- Made by Tom John (https://www.tomjohn.design/?utm_source=whattheport)

## What it does

- **Every dev server at a glance.** Port, project name, git branch, uptime and memory for each local server, with stable port colors and a whole-Mac memory bar for servers, other apps and free RAM. Sort the list by usage, recency, name or port.
- **Knows which agent started it.** Servers launched by Claude Code, Codex, Conductor or [Pane](https://runpane.com) link back to the session that started them, so you can resume the conversation (`claude --resume`, `codex resume`), find the Conductor workspace, or open the Pane terminal that started the server. Server details show how much disk that Conductor or Pane workspace takes, and a setting shows it under each server’s memory in the list. While a Claude Code or Codex agent is working, its server’s port shimmers.
- **Leak detection.** When a server passes 2 GB of memory or grows more than 500 MB in ten minutes and holds it for 30 seconds, its memory reading and the menu bar icon turn amber and you get one notification with Details, Stop and Snooze. A build step that spikes and exits doesn’t count. Thresholds are adjustable.
- **Resource charts.** Ten minutes of memory and CPU history per server, summed across its own process tree.
- **Clean up.** Preselects servers from deleted git worktrees or idle for hours, then stops each server’s own process tree in bulk. Postgres, Redis, MongoDB and MySQL are protected by default. Cleanup can be Off, Ask or Automatic; fast-growing servers are never stopped automatically.
- **Stop and restart.** Stop sends SIGTERM to the server’s own process tree, then SIGKILL after a short delay. Restart reruns the original command in the same folder.
- **Pause and resume.** Pause freezes the server’s own process tree with SIGSTOP: it keeps its port and memory but uses no CPU, and requests wait until you resume it with SIGCONT. Pause multiple picks several at once, leaving out protected databases. Clean up doesn’t suggest or automatically stop paused servers. If you started the server itself in a terminal, without a launcher like `npm run dev`, the shell reports it as suspended; after resuming, run `fg` there to get Ctrl-C back.
- **Containers.** Ports published by Docker Desktop, OrbStack, Colima, Rancher Desktop and Kiri containers are grouped below native servers, one group per compose project, with the runtime, the compose folder’s git branch and the group’s total memory. Each row shows the service with its icon, the image, and the container’s memory and CPU. Stop, Restart and Pause act on the container through the runtime’s Docker Engine socket (like `docker stop`), never on the runtime itself, and Stop all stops a whole group. Clean up only lists a container when it leaks, and database images are protected. Turn it off in Settings → Integrations.
- **Cloud hand-over (optional).** Turn it on in Settings → Cloud and close the lid: each Claude Code session that's working in a terminal or in Conductor moves, with its project and conversation, to a cloud computer in your own Vercel Sandbox or boat account. Claude keeps working there while the Mac sleeps and can run commands. On Macs with a lid angle sensor the hand-over starts as the lid closes past 45°, or the angle you set in Settings → Cloud, which shows the lid's angle live; on others it runs as the Mac goes to sleep. A soft chime plays as the sessions leave and again when their work comes back, with a tap on the trackpad if you're touching it (Settings → Cloud → Play a sound). Claude keeps working on the Mac while its project copies, and only stops for the few seconds it takes to switch over. macOS waits about 25 seconds before it sleeps, so a project that can't be copied in time stays on the Mac with Claude still working in it, and a notification says so. Opening the lid brings the work back, with a notification and a card in the popover for each session showing the last thing Claude said and how many files changed. A terminal session reopens in a new window with a message already sent: Claude carries on if it was still working, or sums up what it did if it had finished. Conductor doesn't let other apps message its chats, so for a Conductor session click the notification or the card: it copies the message and opens that chat for you to paste it (Claude remembers the cloud's work, though Conductor's chat doesn't show those turns). If a session stopped and couldn't move, its card says why and opens it the same way. The changes land as uncommitted changes, or on a `wtp/cloud-…` branch if you edited the project meanwhile. You can also move work without closing the lid, whether or not the lid setting is on: once setup is done, the popover's footer has a Cloud button, which lists every project Claude is working in with a button to move each one. Each project in the cloud gets a row below your servers that says how long it's been there or whether Claude has finished, with a Bring back button. Sessions in the same project move together. Work moved this way stays in the cloud, even when the lid opens, until you bring it back, so bring a session back before continuing it on the Mac. Ignored files such as `.env` never leave the Mac. Sessions run by other apps through Claude Code's SDK stay on the Mac. Vercel Sandbox is the default and needs nothing more than the Vercel CLI you're signed in to (`vercel login`); boat needs an API key. Either way it needs a Claude Code token from `claude setup-token`. Keys and the token are kept in the Keychain. Settings → Cloud lists each step as ready or missing, with buttons that open your terminal to install or sign in to the Vercel CLI and to get the Claude Code token, so you only approve the sign-ins in your browser. Its Try it section shows the lid's angle live and rehearses closing the lid, chimes included, without moving anything.
- **Previews and pull requests (optional).** A Vercel preview button and the branch’s pull request, through the GitHub CLI you’re already signed in to.
- **Terminal UI.** `wtp` shows the same servers, details and Clean up in your terminal. `wtp list --json` prints them as JSON for scripts and coding agents.
- **Global shortcut.** ⌥⌘P opens the popover.
- **Interface language.** English, German, French, Spanish, Simplified Chinese, Hebrew, Japanese and Ukrainian. Select a language on the first onboarding screen or in Settings → General → Language; changes apply immediately. System default follows the Mac’s preferred languages, with English fallback. Hebrew uses right-to-left layout. `wtp language` reads the shared app preference; `wtp language ja` sets it; `wtp language system` restores automatic selection. The TUI, command help and JSON remain English; user data and commands stay unchanged. The first onboarding screen previews sample Servers rows in the chosen language. The site’s Languages section shows the Servers popover demo in each language, using the app’s own translations.
- **Native.** Written in Swift. No Electron, no Dock icon. Light and dark mode.

## Install

1. Download https://whattheport.dev/WhatThePort.dmg and open it.
2. Drag WhatThePort onto the Applications shortcut, then open it from Applications.
3. Start a dev server, then click the dot grid in the menu bar or press ⌥⌘P.

The prebuilt download is for Apple Silicon Macs running macOS 14 Sonoma or later. Updates are signed and install automatically: restart from the notification when one is ready, or the app installs it by itself when your Mac is next idle or locked. The app checks every 4 hours, and installs urgent fixes within minutes of finding them. To build from source you need Swift 5.9 or later: `cd WhatThePort && swift build`.

## The wtp command

Onboarding offers to install `wtp`, or click Install… in Settings → General → Terminal. It links `/usr/local/bin/wtp` to the app.

```
wtp               Browse, open and stop servers
wtp list          Print servers and exit
wtp list --json   Print servers as JSON
wtp --version     Print the version
```

`wtp list --json` prints an array of servers. Each has `port`, `url`, `pid` (for container rows, a `container` object with `id`, `name`, `image`, `runtime`, `composeProject` and `composeService` instead), `name`, `branch`, `framework`, `folder`, `command`, `startedAt`, `memoryBytes`, `cpuPercent`, `status` (`running`, `attention`, `idle` or `paused`), `protected`, `processes` and, when an agent started it, `session` (`kind`, `id`, `title`).

## How it works

WhatThePort reads listening TCP sockets with `lsof`, then inspects each server’s process tree through `libproc` and `sysctl`: memory footprint, CPU time, working directory, arguments and environment. From the working directory it finds the project manifest (package.json, pyproject.toml, Cargo.toml, go.mod, Gemfile), framework and git branch. Session links come from environment variables that Claude Code, Conductor and Pane pass to the commands they run, and from Codex’s session files. Whether an agent is working comes from Claude Code’s session status files in `~/.claude/sessions` and the open task in Codex’s session log. It rescans every 2 seconds. In monorepos, sibling servers stay separate from their shared task runner. When one process serves several ports, each row shows its server’s usage; totals count each process once, and the memory bar divides shared usage between those ports. Pausing, stopping or restarting that process affects all ports it serves.

By default it watches ports 3000–65535 and processes that look like dev servers: node, bun, deno, python, uvicorn, gunicorn, ruby, rails, puma, php, java, go, cargo, dotnet, elixir, nginx, postgres, redis, mongod, mysql and more. Both are configurable in Settings → Ports & processes. Standard Homebrew and python.org framework interpreters are supported, including their Python.app wrapper; backends embedded in desktop apps remain excluded. Ports held by a container runtime’s helper are the exception: they’re shown as container rows, matched to their container through the runtime’s Docker Engine socket.

Frameworks it recognizes include Next.js, Nuxt, Remix, Astro, SvelteKit, Vite, Expo, Angular, Create React App, Hono, Express, Storybook, Django, FastAPI, Flask, Rails, Rust and Go.

## Privacy

There’s no account and no analytics SDK. Everything the app shows comes from your Mac and stays there. It only goes online to check for updates, to send an anonymous once-a-day count of which features were used (no identifiers, and you can turn it off), and, if you turn them on, to look up Vercel previews and pull requests through the GitHub CLI. If you turn on the cloud hand-over, closing the lid, or pressing Move to cloud, sends the working sessions' projects (never ignored files such as `.env`), conversations and your Claude Code token to a cloud computer in your own Vercel or boat account, with no WhatThePort server in between; the token is deleted there when the work comes back.

## FAQ

### Is WhatThePort free?

Yes. It’s free and open source under the MIT license, with no account and no paid tier. There’s an optional tip jar. Once a month the app asks for a tip or a share. It stops after you tip, or you can turn it off in Settings → About.

### Does it work on Intel Macs or older macOS?

The prebuilt download is for Apple Silicon Macs on macOS 14 Sonoma or later. You can build it from source with Swift 5.9 or later.

### How is it different from `lsof` or `npx kill-port`?

Those answer one question about one port. WhatThePort keeps every dev server in view all the time, names them by project and branch, shows memory and CPU for the server’s own process tree, warns you about leaks, links servers to the agent session that started them, and stops the whole tree, not just one PID.

### Will it stop my database?

Not unless you choose to. Postgres, Redis, MongoDB and MySQL are protected from Clean up by default, and you can edit the protected list.

### Can a coding agent use it?

Yes. `wtp list --json` gives agents a machine-readable list of every server, its port, folder, branch, status and the session that started it, so an agent can reuse a running server instead of starting a duplicate on the next port.

### Does it show Docker containers?

Yes, for Docker Desktop, OrbStack, Colima, Rancher Desktop and Kiri. Each published container port gets its own row with the container’s name, memory and CPU, and the git branch of the folder `docker compose` ran in. Stopping it stops that container, not the runtime. Clean up only suggests a container when it leaks, because its traffic can stay inside the compose network where the Mac can’t see it. Database images such as Postgres, Redis, MySQL, MariaDB and MongoDB are protected. `wtp list --json` gives container rows a `container` object instead of a `pid`, so scripts can’t signal the runtime by mistake.

### Where is the menu bar icon?

It’s a small 5×5 dot grid showing a colon. If the menu bar is full, macOS hides icons that don’t fit: click » at its edge on macOS 27, or check System Settings → Menu Bar. Opening WhatThePort again from Finder or Spotlight shows the popover.
