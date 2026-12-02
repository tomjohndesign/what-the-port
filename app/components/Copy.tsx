import styles from './landing.module.css'
import { LanguageHeadline } from './LanguageHeadline'
import {
  AppleIcon,
  ClaudeIcon,
  CodexIcon,
  Colon,
  type ColonState,
  ConductorIcon,
  GitHubIcon,
  PaneIcon,
  VercelIcon,
} from './icons'
import { track } from '@vercel/analytics'
import { portColor } from './servers'
import { DOWNLOAD_URL, GITHUB_URL } from './sections'

// Marketing copy for each section. Shared by the laptop screen and the small-screen layout.

function PortLabel({ port, colon, label }: { port: string; colon: ColonState; label: string }) {
  return (
    <div className={styles.portLabel}>
      <Colon state={colon} color={portColor(port)} />
      <span className={styles.portLabelPort} style={{ color: portColor(port) }}>
        {port}
      </span>
      <span className={styles.portLabelName}>{label}</span>
    </div>
  )
}

export function Cta({ stars, location }: { stars: number | null; location: string }) {
  return (
    <div className={styles.cta}>
      <div className={styles.ctaButtons}>
        <a className={styles.download} href={DOWNLOAD_URL} download onClick={() => track('Download', { location })}>
          <AppleIcon />
          Download for macOS
        </a>
        <a className={styles.github} href={GITHUB_URL} target="_blank" rel="noopener noreferrer">
          <GitHubIcon />
          Star on GitHub
          {stars !== null && <span className={styles.githubCount}>{stars}</span>}
        </a>
      </div>
      <p className={styles.ctaMeta}>Free and open source · macOS 14 or later · No account</p>
    </div>
  )
}

const TOOLS = [
  { name: 'Claude Code', detail: 'claude --resume', icon: <ClaudeIcon color="#F5F5F7" size={14} width={1.3} /> },
  { name: 'Codex', detail: 'codex resume', icon: <CodexIcon color="#F5F5F7" size={14} width={1.1} /> },
  { name: 'Conductor', detail: 'workspace name', icon: <ConductorIcon /> },
  { name: 'Pane', detail: 'opens the terminal', icon: <PaneIcon /> },
  { name: 'Vercel', detail: 'preview per branch', icon: <VercelIcon /> },
]

const COMMANDS = [
  { name: 'wtp', detail: 'Browse, open and stop servers' },
  { name: 'wtp list', detail: 'Print them and exit' },
  { name: 'wtp list --json', detail: 'For scripts and agents' },
  { name: 'wtp language de', detail: 'Set the Mac app’s language' },
]

export function VercelMark({ size = 12, color = '#FFFFFF' }: { size?: number; color?: string }) {
  return (
    <svg width={size} height={size * 0.87} viewBox="0 0 76 65" aria-hidden>
      <path d="M37.5 0L75 65H0L37.5 0Z" fill={color} />
    </svg>
  )
}

const FACTS = [
  { name: 'Native', detail: 'Swift, no Electron, no Dock icon.' },
  { name: 'Private', detail: 'Nothing leaves your Mac.' },
  { name: 'Shortcut', detail: '⌥⌘P', mono: true },
]

export function SectionCopy({ index, stars }: { index: number; stars: number | null }) {
  switch (index) {
    case 0:
      return (
        <div className={styles.copy}>
          <h1 className={styles.headline}>Every dev server on your Mac, in the menu bar.</h1>
          <p className={styles.body}>
            What it is, what branch it’s on, which agent started it, and what it’s costing you. Stop the ones you forgot
            about in one click.
          </p>
          <Cta stars={stars} location="hero" />
        </div>
      )
    case 1:
      return (
        <div className={styles.copy}>
          <PortLabel port="3000" colon="on" label="Sessions" />
          <h2 className={styles.headline}>Knows which agent started it.</h2>
          <p className={styles.body}>
            Servers launched by Claude Code, Codex, Conductor or Pane link back to the session that started them, and the port shimmers while
            that agent is working. Pick up the conversation, check the branch, or open the Vercel preview for the same commit.
          </p>
          <ul className={styles.list}>
            {TOOLS.map((tool) => (
              <li key={tool.name} className={styles.listRow}>
                <span className={styles.toolIcon}>{tool.icon}</span>
                <span className={styles.listName}>{tool.name}</span>
                <span className={styles.listDetail}>{tool.detail}</span>
              </li>
            ))}
          </ul>
        </div>
      )
    case 2:
      return (
        <div className={styles.copy}>
          <PortLabel port="6006" colon="amber" label="Leaks" />
          <h2 className={styles.headline}>Notices before your fans do.</h2>
          <p className={styles.body}>
            When a server passes 2 GB or grows 500 MB in ten minutes, the menu bar turns amber and you get one quiet
            notification. Crashed, hung and failed preview builds get flagged too.
          </p>
        </div>
      )
    case 3:
      return (
        <div className={styles.copy}>
          <PortLabel port="8000" colon="idle" label="Clean up" />
          <h2 className={styles.headline}>Stops the ones you forgot.</h2>
          <p className={styles.body}>
            Clean up selects servers from deleted worktrees or idle for hours. Tick the ones to go and WhatThePort stops
            each server’s own process tree, keeping sibling servers separate. Postgres and Redis are protected by default.
          </p>
        </div>
      )
    case 4:
      return (
        <div className={styles.copy}>
          <PortLabel port="5173" colon="on" label="Terminal" />
          <h2 className={styles.headline}>WTP TUI</h2>
          <p className={styles.body}>
            Type <span className={styles.inlineMono}>wtp</span> for the same servers, details and Clean up in your
            terminal, in its own colours. Click the window and try it: arrow keys to move, space for actions, q to quit.
          </p>
          <ul className={styles.list}>
            {COMMANDS.map((command) => (
              <li key={command.name} className={styles.listRow}>
                <span className={`${styles.listName} ${styles.inlineMono}`}>{command.name}</span>
                <span className={styles.factDetail}>{command.detail}</span>
              </li>
            ))}
          </ul>
        </div>
      )
    case 5:
      return (
        <div className={styles.copy}>
          <PortLabel port="8080" colon="on" label="Translations" />
          <LanguageHeadline />
          <p className={styles.body}>
            English, German, French, Spanish, Simplified Chinese, Hebrew, Japanese and Ukrainian.
            Choose your language on the first onboarding screen or in Settings.
            Changes apply immediately, with right-to-left layouts for Hebrew.
          </p>
          <p className={styles.body}>
            Follows your Mac’s preferred languages by default. Project names, paths and commands stay as you wrote them.
            The terminal interface stays in English.
          </p>
          <a className={styles.github} href="/guides/change-app-language">About translations <span aria-hidden>↗</span></a>
        </div>
      )
    case 6:
      return (
        <div className={styles.copy}>
          <div className={styles.portLabel}>
            <VercelMark size={12} />
            <span className={styles.portLabelName}>Cloud</span>
          </div>
          <h2 className={styles.headline}>Close the lid. Your agents keep working.</h2>
          <p className={styles.body}>
            Claude Code sessions working in a terminal or in Conductor move to a Vercel Sandbox in your own account while
            your Mac sleeps. Open the lid and their work comes back, as uncommitted changes or on its own branch.
          </p>
        </div>
      )
    default:
      return (
        <div className={styles.copy}>
          <h2 className={styles.headline}>Know what’s running.</h2>
          <p className={styles.body}>Two white dots when everything’s fine. You’ll know when it isn’t.</p>
          <Cta stars={stars} location="get-it" />
          <ul className={styles.list}>
            {FACTS.map((fact) => (
              <li key={fact.name} className={styles.listRow} style={{ height: 44 }}>
                <span className={styles.listName} style={{ flexGrow: 0, width: 120 }}>
                  {fact.name}
                </span>
                <span className={fact.mono ? styles.listDetail : styles.factDetail}>{fact.detail}</span>
              </li>
            ))}
          </ul>
        </div>
      )
  }
}
