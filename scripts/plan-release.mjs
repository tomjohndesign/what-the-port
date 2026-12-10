// The app releases at most once a day, because installed copies have to restart
// to update. The site deploys on every merge and reuses the published app.
// The deploy runs this first to decide what to do, and writes to $GITHUB_OUTPUT:
//   release  true to build and publish a new app version
//   deploy   true to deploy the site (a daily run with no app changes, or after a release that day, does nothing)
//   urgent   true to mark that version urgent, so copies install it within minutes
//   version, build, commit  the published app the site reuses when release is false
// Usage: node scripts/plan-release.mjs <push|schedule|workflow_dispatch> [--release-app] [--urgent]
// --urgent releases straight away too, and only works on a run started by hand.
// Needs full git history.
import { execFileSync } from 'node:child_process'
import { appendFileSync } from 'node:fs'

const SITE = 'https://whattheport.dev'
// Changes here change the app. Its docs and tests don't.
const APP_PATHS = ['WhatThePort', ':(exclude,glob)WhatThePort/**/*.md', ':(exclude)WhatThePort/Tests']

const VERSION_RE = /^\d+\.\d+(?:\.\d+)*$/
const BUILD_RE = /^\d+$/
const SHA_RE = /^[0-9a-f]{40}$/

const [event, ...flags] = process.argv.slice(2)
const urgent = flags.includes('--urgent')
const requested = urgent || flags.includes('--release-app')
const fail = (message) => {
  console.error(`plan-release: ${message}`)
  process.exit(1)
}
if (urgent && event !== 'workflow_dispatch') fail('only a run started by hand can release an urgent update.')
const git = (...args) => execFileSync('git', args, { encoding: 'utf8' }).trim()
const succeeds = (...args) => {
  try {
    execFileSync('git', args, { stdio: 'ignore' })
    return true
  } catch {
    return false
  }
}

async function fetchText(path) {
  let lastError = null
  for (let attempt = 1; attempt <= 3; attempt++) {
    try {
      const response = await fetch(SITE + path, { signal: AbortSignal.timeout(15_000) })
      if (response.status === 404) return { status: 404, text: '' }
      if (response.ok) return { status: response.status, text: await response.text() }
      lastError = new Error(`HTTP ${response.status} from ${SITE + path}`)
    } catch (error) {
      lastError = error
    }
    if (attempt < 3) await new Promise((resolve) => setTimeout(resolve, attempt * 1000))
  }
  fail(`could not read ${SITE + path}: ${lastError?.message ?? lastError}`)
}

function validateRelease(candidate, source) {
  if (!candidate || typeof candidate !== 'object') fail(`${source} is not a JSON object.`)
  const version = String(candidate.version ?? '')
  const build = String(candidate.build ?? '')
  const commit = String(candidate.commit ?? '')
  if (!VERSION_RE.test(version)) fail(`${source} has invalid version: ${JSON.stringify(version)}`)
  if (!BUILD_RE.test(build)) fail(`${source} has invalid build: ${JSON.stringify(build)}`)
  if (!SHA_RE.test(commit)) fail(`${source} has invalid commit: ${JSON.stringify(commit)}`)
  return { version, build, commit }
}

// Each release publishes /release.json. Releases from before it only have the
// feed, whose build is the number of commits on main at the released commit.
async function published() {
  const releaseResp = await fetchText('/release.json')
  if (releaseResp.status !== 404) {
    let parsed
    try {
      parsed = JSON.parse(releaseResp.text)
    } catch {
      fail('published /release.json is not valid JSON.')
    }
    return validateRelease(parsed, '/release.json')
  }

  const feedResp = await fetchText('/updates/appcast.xml')
  if (feedResp.status === 404) return null
  const item = feedResp.text.match(/<item>[\s\S]*?<\/item>/)?.[0] ?? ''
  const build = item.match(/<sparkle:version>(\d+)<\/sparkle:version>/)?.[1]
  const version = item.match(/<sparkle:shortVersionString>([^<]+)<\/sparkle:shortVersionString>/)?.[1]
  if (!build || !version) fail('published /updates/appcast.xml is missing version metadata.')
  const commits = git('rev-list', '--first-parent', 'HEAD').split('\n').filter(Boolean)
  const targetIndex = commits.length - Number(build)
  const candidate = targetIndex >= 0 && targetIndex < commits.length ? commits[targetIndex] : null
  const commit =
    candidate && git('rev-list', '--count', candidate) === build
      ? candidate
      : commits.find((sha) => git('rev-list', '--count', sha) === build)
  if (!commit) fail(`could not find commit for published build ${build}.`)
  return validateRelease({ version, build, commit }, '/updates/appcast.xml')
}

// The schedule has a retry, so a release earlier the same day (UTC) is enough.
// The signed feed's date is when the live app was built.
async function releasedToday() {
  const { text } = await fetchText('/updates/appcast.xml')
  const date = new Date(text.match(/<pubDate>([^<]+)<\/pubDate>/)?.[1] ?? NaN)
  return !Number.isNaN(date.getTime()) && date.toISOString().slice(0, 10) === new Date().toISOString().slice(0, 10)
}

const current = requested ? null : await published()
const appChanged = () =>
  !succeeds('merge-base', '--is-ancestor', current.commit, 'HEAD') ||
  !succeeds('diff', '--quiet', current.commit, 'HEAD', '--', ...APP_PATHS)

let release, deploy, reason
if (requested) {
  ;[release, deploy, reason] = [true, true, `${urgent ? 'an urgent' : 'a'} release was requested`]
} else if (!current) {
  ;[release, deploy, reason] = [true, true, 'no app is published yet']
} else if (event === 'schedule') {
  const changed = appChanged()
  release = deploy = changed && !(await releasedToday())
  reason = release
    ? `the app changed since ${current.version}`
    : changed
      ? `${current.version} was already released today`
      : `the app hasn't changed since ${current.version}`
} else {
  ;[release, deploy, reason] = [false, true, `the site reuses ${current.version}; the app releases daily`]
}

const outputs = { release, deploy, urgent, ...(release ? {} : current) }
if (process.env.GITHUB_OUTPUT) {
  const lines = Object.entries(outputs).map(([k, v]) => {
    const str = String(v)
    if (/[\r\n]/.test(k) || /[\r\n]/.test(str)) fail(`refusing to write multiline output for ${k}.`)
    return `${k}=${str}\n`
  })
  appendFileSync(process.env.GITHUB_OUTPUT, lines.join(''))
}
console.log(`plan-release: ${release ? 'release the app' : deploy ? 'deploy the site only' : 'nothing to do'}, because ${reason}.`)
