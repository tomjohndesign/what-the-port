// Production must serve the latest app release. The deploy workflow puts it in
// public/, either freshly built or carried over from production, and sets
// Info.plist to its version. Nothing else should publish a download.
import { createHash, createPublicKey, verify } from 'node:crypto'
import { closeSync, existsSync, openSync, readFileSync, readSync, statSync } from 'node:fs'

const production = process.env.VERCEL_ENV === 'production' || process.env.VERCEL_TARGET_ENV === 'production'
if (!production) process.exit(0)

const fail = (message) => {
  console.error(`check-download: ${message}`)
  console.error('Deploy production through .github/workflows/deploy.yml, which publishes the app first.')
  process.exit(1)
}

const sha256 = (file) => createHash('sha256').update(readFileSync(file)).digest('hex')

function verifyEd25519(publicKeyBase64, file, signatureBase64) {
  const rawKey = Buffer.from(publicKeyBase64.trim(), 'base64')
  if (rawKey.length !== 32) fail('SPARKLE_PUBLIC_KEY is not a 32-byte Ed25519 public key.')
  const spkiPrefix = Buffer.from('302a300506032b6570032100', 'hex')
  const key = createPublicKey({ key: Buffer.concat([spkiPrefix, rawKey]), format: 'der', type: 'spki' })
  const signature = Buffer.from(signatureBase64.trim(), 'base64')
  if (signature.length !== 64) fail('the update feed has an invalid sparkle:edSignature length.')
  if (!verify(null, readFileSync(file), key, signature)) {
    fail(`${file} failed Ed25519 signature verification against SPARKLE_PUBLIC_KEY.`)
  }
}

// The download is a disk image. Every UDIF image ends with a 512-byte "koly" trailer.
const dmg = 'public/WhatThePort.dmg'
if (!existsSync(dmg)) fail(`${dmg} is missing.`)
const dmgSize = statSync(dmg).size
if (dmgSize < 512) fail(`${dmg} is truncated (${dmgSize} bytes).`)
const trailer = Buffer.alloc(4)
const fd = openSync(dmg, 'r')
try {
  readSync(fd, trailer, 0, 4, dmgSize - 512)
} finally {
  closeSync(fd)
}
if (trailer.toString('latin1') !== 'koly') fail(`${dmg} isn't a disk image.`)

// Every release records its version, build and commit, so later deploys can reuse it.
const plist = readFileSync('WhatThePort/Info.plist', 'utf8')
const build = plist.match(/<key>CFBundleVersion<\/key>\s*<string>([^<]+)<\/string>/)?.[1]
const version = plist.match(/<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/)?.[1]
const releasePath = 'public/release.json'
if (!existsSync(releasePath)) fail(`${releasePath} is missing.`)
const release = JSON.parse(readFileSync(releasePath, 'utf8'))
if (String(release.build) !== build) fail(`${releasePath} isn't for build ${build}.`)
if (String(release.version) !== version) fail(`${releasePath} version (${release.version}) doesn't match Info.plist (${version}).`)
if (!/^[0-9a-f]{40}$/.test(String(release.commit ?? ''))) fail(`${releasePath} has an invalid commit SHA.`)
if (release.dmgSha256 && sha256(dmg) !== release.dmgSha256) {
  fail(`${dmg} SHA-256 does not match ${releasePath}.`)
}

// Signed releases also publish the feed. Its newest item must be the release's
// build, its update archive must be published alongside it, and when
// SPARKLE_PUBLIC_KEY is configured, the feed must be present and cryptographically valid.
const feed = 'public/updates/appcast.xml'
const publicKey = (process.env.SPARKLE_PUBLIC_KEY ?? '').trim()
if (publicKey && !existsSync(feed)) {
  fail(`${feed} is missing, but SPARKLE_PUBLIC_KEY is configured. Refusing to drop auto-updates.`)
}
if (existsSync(feed)) {
  const item = readFileSync(feed, 'utf8').match(/<item>[\s\S]*?<\/item>/)?.[0] ?? ''
  const feedBuild = item.match(/<sparkle:version>([^<]+)<\/sparkle:version>/)?.[1]
  const url = item.match(/<enclosure[^>]*\surl="([^"]+)"/)?.[1] ?? ''
  const length = Number(item.match(/<enclosure[^>]*\slength="(\d+)"/)?.[1])
  const edSignature = item.match(/<enclosure[^>]*\ssparkle:edSignature="([^"]+)"/)?.[1] ?? ''
  if (!url.startsWith('https://whattheport.dev/updates/')) {
    fail(`the update feed enclosure URL isn't on https://whattheport.dev/updates/: ${url}`)
  }
  const filename = url.slice('https://whattheport.dev/updates/'.length)
  if (!/^[A-Za-z0-9._-]+\.zip$/.test(filename)) {
    fail(`unexpected update archive filename: ${filename}`)
  }
  const archive = `public/updates/${filename}`
  if (feedBuild !== build) fail(`the update feed is for build ${feedBuild}, but Info.plist is build ${build}.`)
  if (!existsSync(archive) || statSync(archive).size !== length) fail(`${archive} isn't the build ${build} update archive.`)
  if (release.archiveSha256 && sha256(archive) !== release.archiveSha256) {
    fail(`${archive} SHA-256 does not match ${releasePath}.`)
  }
  if (!edSignature) fail('the update feed enclosure is missing sparkle:edSignature.')
  if (publicKey) verifyEd25519(publicKey, archive, edSignature)
}
console.log('check-download: the download matches this release.')
