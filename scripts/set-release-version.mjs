// Sets the app version in the checkout's Info.plist during the deploy.
//
// `node scripts/set-release-version.mjs` numbers a new release: the build is the
// number of commits on main, and the version adds it to the major and minor set
// in the file. Installed copies only update when the build goes up. It also
// writes dist/release.json, which the site publishes as /release.json so later
// deploys know which app is live and which commit it came from. Needs full git history.
//
// The update feed only lists the newest release, so each one also names the last
// urgent build, and copies older than that keep treating what they find as
// urgent. This writes that build to $GITHUB_OUTPUT as urgent_build for release.sh:
// the new build with `--urgent`, otherwise the one in the published feed, if any.
//
// `node scripts/set-release-version.mjs --published public/release.json` sets the
// version to an app that's already published, for deploys that reuse it.
import { execFileSync } from 'node:child_process'
import { appendFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'

const SITE = 'https://whattheport.dev'
const PLIST = 'WhatThePort/Info.plist'
const VERSION_RE = /^\d+\.\d+(?:\.\d+)*$/
const BUILD_RE = /^\d+$/

const fail = (message) => {
  console.error(`set-release-version: ${message}`)
  process.exit(1)
}

const plist = readFileSync(PLIST, 'utf8')
const key = (name) => new RegExp(`(<key>${name}</key>\\s*<string>)([^<]*)(</string>)`)
const write = (version, build) => {
  const shortRe = key('CFBundleShortVersionString')
  const buildRe = key('CFBundleVersion')
  if (!shortRe.test(plist) || !buildRe.test(plist)) {
    fail(`${PLIST} is missing CFBundleShortVersionString or CFBundleVersion.`)
  }
  writeFileSync(
    PLIST,
    plist
      .replace(shortRe, (_, open, __, close) => open + version + close)
      .replace(buildRe, (_, open, __, close) => open + build + close),
  )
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

const [flag, path] = process.argv.slice(2)
if (flag === '--published') {
  const { version, build } = JSON.parse(readFileSync(path, 'utf8'))
  if (!VERSION_RE.test(String(version ?? '')) || !BUILD_RE.test(String(build ?? ''))) {
    fail(`${path} needs a valid version and build.`)
  }
  write(String(version), String(build))
  console.log(`set-release-version: ${version} (build ${build}), the published app.`)
  process.exit(0)
}

if (execFileSync('git', ['rev-parse', '--is-shallow-repository'], { encoding: 'utf8' }).trim() === 'true') {
  fail("the checkout is shallow, so it can't count commits. Use fetch-depth: 0.")
}
const build = Number(execFileSync('git', ['rev-list', '--count', 'HEAD'], { encoding: 'utf8' }).trim())
const commit = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim()

// A rewritten main could count lower than what's published, and installed copies
// would silently ignore it. Fail closed on network/5xx errors; treat only HTTP 404
// on both appcast.xml and release.json as a first-ever release.
const feedResp = await fetchText('/updates/appcast.xml')
const feedVersions = [...feedResp.text.matchAll(/<sparkle:version>(\d+)<\/sparkle:version>/g)].map((m) => Number(m[1]))
let published = feedVersions.length > 0 ? Math.max(...feedVersions) : 0

const releaseResp = await fetchText('/release.json')
if (releaseResp.status !== 404) {
  let meta
  try {
    meta = JSON.parse(releaseResp.text)
  } catch {
    fail('published /release.json is not valid JSON.')
  }
  if (!BUILD_RE.test(String(meta.build ?? ''))) fail(`published /release.json has invalid build: ${meta.build}`)
  published = Math.max(published, Number(meta.build))
}

if (build <= published) fail(`this commit would be build ${build}, but build ${published} is already published.`)

const markers = [...feedResp.text.matchAll(/<sparkle:criticalUpdate\b([^>]*)>/g)].map((m) => {
  const marker = m[1].match(/\ssparkle:version="(\d+)"/)?.[1]
  if (!marker) fail("the published feed's urgent marker doesn't name a build, so it can't be carried forward.")
  return Number(marker)
})
const urgentBuild = flag === '--urgent' ? build : markers.length > 0 ? Math.max(...markers) : ''

const [major, minor] = plist.match(key('CFBundleShortVersionString'))?.[2].split('.') ?? []
if (!major || !minor) fail(`${PLIST} needs a CFBundleShortVersionString like 2.6.`)
const version = `${major}.${minor}.${build}`

write(version, build)
mkdirSync('dist', { recursive: true })
writeFileSync('dist/release.json', `${JSON.stringify({ version, build: String(build), commit }, null, 2)}\n`)
if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, `urgent_build=${urgentBuild}\n`)
console.log(
  `set-release-version: ${version} (build ${build}), up from build ${published}. ` +
    (urgentBuild ? `Urgent for copies older than build ${urgentBuild}.` : 'Not urgent for any copy.'),
)
