const fs = require('fs')
const path = require('path')

// CI builds the download into public/ for each production deploy; it's never
// checked in. Anywhere it's missing (local dev, preview deployments), downloads
// go to production, which always has the latest release. Production builds
// can't run without it (scripts/check-download.mjs), so this can't loop.
const hasDownload = fs.existsSync(path.join(__dirname, 'public/WhatThePort.dmg'))

// The app's tip jar opens /tip, so the payment page can change without an app
// update. Set TIP_URL (a Stripe Payment Link) in the Vercel project. Without it,
// /tip goes to production, which can't build without it (scripts/check-tip.mjs).
const tipUrl = process.env.TIP_URL || 'https://whattheport.dev/tip'

// The Mac app's version, for the site's structured data (lib/content.ts). CI builds
// with the whole repo; anywhere the app source is missing, the version is left out.
let appVersion = ''
try {
  const plist = fs.readFileSync(path.join(__dirname, 'WhatThePort/Info.plist'), 'utf8')
  appVersion = plist.match(/<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/)?.[1] ?? ''
} catch {}

const isDev = process.env.NODE_ENV !== 'production'
const isPreview = process.env.VERCEL_ENV === 'preview'

const scriptSrc = ["'self'", "'unsafe-inline'", 'https://va.vercel-scripts.com']
if (isDev) scriptSrc.push("'unsafe-eval'")
if (isPreview) scriptSrc.push('https://vercel.live')

const styleSrc = ["'self'", "'unsafe-inline'"]
if (isPreview) styleSrc.push('https://vercel.live')

const fontSrc = ["'self'", 'data:']
if (isPreview) fontSrc.push('https://vercel.live', 'https://assets.vercel.com')

const connectSrc = [
  "'self'",
  'https://api.github.com',
  'https://vitals.vercel-insights.com',
  'https://va.vercel-scripts.com',
]
if (isDev) connectSrc.push('ws:', 'wss:')
if (isPreview) connectSrc.push('https://vercel.live', 'wss://ws-us3.pusher.com', 'https://sockjs-us3.pusher.com')

const cspDirectives = [
  "default-src 'self'",
  `script-src ${scriptSrc.join(' ')}`,
  `style-src ${styleSrc.join(' ')}`,
  "img-src 'self' data: https:",
  `font-src ${fontSrc.join(' ')}`,
  `connect-src ${connectSrc.join(' ')}`,
  "frame-ancestors 'none'",
  "object-src 'none'",
  "base-uri 'self'",
  "form-action 'self'",
]
if (isPreview) cspDirectives.push("frame-src 'self' https://vercel.live")

const securityHeaders = [
  { key: 'Content-Security-Policy', value: cspDirectives.join('; ') },
  { key: 'X-Frame-Options', value: 'DENY' },
  { key: 'X-Content-Type-Options', value: 'nosniff' },
  { key: 'Referrer-Policy', value: 'strict-origin-when-cross-origin' },
  { key: 'Permissions-Policy', value: 'camera=(), microphone=(), geolocation=(), interest-cohort=()' },
  ...(isDev ? [] : [{ key: 'Strict-Transport-Security', value: 'max-age=63072000; includeSubDomains; preload' }]),
]

/** @type {import('next').NextConfig} */
const nextConfig = {
  env: { APP_VERSION: appVersion },
  async headers() {
    return [
      { source: '/(.*)', headers: securityHeaders },
      { source: '/', headers: [{ key: 'Vary', value: 'Accept' }] },
      { source: '/guides', headers: [{ key: 'Vary', value: 'Accept' }] },
      { source: '/guides/:path*', headers: [{ key: 'Vary', value: 'Accept' }] },
    ]
  },
  async redirects() {
    const tip = { source: '/tip', destination: tipUrl, permanent: false }
    // The download was a zip before 2.4. Keep old links working.
    const legacy = { source: '/WhatThePort.zip', destination: '/WhatThePort.dmg', permanent: false }
    if (hasDownload) return [tip, legacy]
    return [tip, legacy, { source: '/WhatThePort.dmg', destination: 'https://whattheport.dev/WhatThePort.dmg', permanent: false }]
  },
}

module.exports = nextConfig
