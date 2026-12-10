// Tests plan-release.mjs and set-release-version.mjs in a temporary repository
// against a made-up published site, so nothing touches the network.
// Run with `node --test scripts/test-release-scripts.mjs`.
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { after, test } from 'node:test'

const scripts = import.meta.dirname
const repo = mkdtempSync(join(tmpdir(), 'wtp-release-'))
after(() => rmSync(repo, { recursive: true, force: true }))

const git = (...args) =>
  execFileSync('git', ['-c', 'user.name=Test', '-c', 'user.email=test@example.com', '-c', 'commit.gpgsign=false', ...args], {
    cwd: repo,
    encoding: 'utf8',
  }).trim()
const plist = readFileSync(resolve(scripts, '../WhatThePort/Info.plist'), 'utf8')
mkdirSync(join(repo, 'WhatThePort'))
writeFileSync(join(repo, 'WhatThePort/Info.plist'), plist)
git('init', '-q', '-b', 'main')
git('add', '-A')
for (const message of ['one', 'two', 'three', 'four', 'five']) git('commit', '-q', '--allow-empty', '-m', message)

// The site has build 3, from yesterday.
const marker = (build) => `<sparkle:criticalUpdate sparkle:version="${build}"></sparkle:criticalUpdate>`
const site = (extra = '') => ({
  '/release.json': JSON.stringify({ version: '2.7.3', build: '3', commit: git('rev-parse', 'HEAD~2') }),
  '/updates/appcast.xml': `<rss><channel><item><pubDate>${new Date(Date.now() - 864e5).toUTCString()}</pubDate>
    <sparkle:version>3</sparkle:version><sparkle:shortVersionString>2.7.3</sparkle:shortVersionString>${extra}</item></channel></rss>`,
})

const stub = `globalThis.fetch = async (url) => {
  const body = JSON.parse(process.env.SITE_FILES)[new URL(url).pathname]
  return new Response(body ?? '', { status: body === undefined ? 404 : 200 })
}`

function run(script, args, files = site()) {
  writeFileSync(join(repo, 'WhatThePort/Info.plist'), plist)
  const output = join(repo, 'output')
  writeFileSync(output, '')
  const result = spawnSync(
    process.execPath,
    ['--import', `data:text/javascript,${encodeURIComponent(stub)}`, join(scripts, script), ...args],
    { cwd: repo, encoding: 'utf8', env: { ...process.env, GITHUB_OUTPUT: output, SITE_FILES: JSON.stringify(files) } },
  )
  const lines = readFileSync(output, 'utf8').split('\n').filter(Boolean)
  return { ok: result.status === 0, error: result.stderr, ...Object.fromEntries(lines.map((line) => line.split(/=(.*)/s).slice(0, 2))) }
}

test('only a run started by hand can be urgent', () => {
  const push = run('plan-release.mjs', ['push'])
  assert.deepEqual([push.release, push.deploy, push.urgent], ['false', 'true', 'false'])
  const daily = run('plan-release.mjs', ['schedule'])
  assert.deepEqual([daily.ok, daily.urgent], [true, 'false'])
  for (const event of ['push', 'schedule']) {
    const refused = run('plan-release.mjs', [event, '--urgent'])
    assert.equal(refused.ok, false)
    assert.equal(refused.release, undefined)
  }
})

test('a release by hand is urgent only when asked', () => {
  const ordinary = run('plan-release.mjs', ['workflow_dispatch', '--release-app'])
  assert.deepEqual([ordinary.release, ordinary.deploy, ordinary.urgent], ['true', 'true', 'false'])
  for (const flags of [['--urgent'], ['--release-app', '--urgent']]) {
    const urgent = run('plan-release.mjs', ['workflow_dispatch', ...flags])
    assert.deepEqual([urgent.release, urgent.deploy, urgent.urgent], ['true', 'true', 'true'])
  }
  const siteOnly = run('plan-release.mjs', ['workflow_dispatch'])
  assert.deepEqual([siteOnly.release, siteOnly.urgent], ['false', 'false'])
})

test('releases name the last urgent build', () => {
  assert.equal(run('set-release-version.mjs', []).urgent_build, '')
  assert.equal(run('set-release-version.mjs', ['--urgent']).urgent_build, '5')
  // Carried forward by ordinary releases, and replaced by a newer urgent one.
  assert.equal(run('set-release-version.mjs', [], site(marker(2))).urgent_build, '2')
  assert.equal(run('set-release-version.mjs', ['--urgent'], site(marker(2))).urgent_build, '5')
})

test('a marker that names no build stops the release', () => {
  const result = run('set-release-version.mjs', [], site('<sparkle:criticalUpdate></sparkle:criticalUpdate>'))
  assert.equal(result.ok, false)
  assert.match(result.error, /urgent marker/)
})
