import { NextResponse, type NextRequest } from 'next/server'

// Anonymous usage from the Mac app (see WhatThePort/Sources/WhatThePort/Engine/Usage.swift).
// Copies that share usage request /usage/<feature> once a day for each feature
// used, so Vercel's request counts per path are installs per feature. Nothing
// is stored or forwarded here; the response is empty.
const FEATURES = new Set([
  'active',
  'popover',
  'shortcut',
  'details',
  'open-browser',
  'open-editor',
  'stop',
  'pause',
  'restart',
  'clean-up',
  'auto-clean-up',
  'memory-alert',
  'resume-session',
  'vercel-preview',
  'pull-request',
  'cloud-handover',
])

// RFC 9110 Accept-header negotiation: respect case-insensitivity and q= weights
// so e.g. `text/markdown;q=0, text/html;q=1` never returns Markdown.
function acceptQuality(accept: string, target: string): { present: boolean; q: number; order: number } {
  const parts = accept.split(',')
  let best = { present: false, q: 0, order: Infinity }
  for (let i = 0; i < parts.length; i++) {
    const tokens = parts[i].trim().split(';').map((s) => s.trim())
    const media = tokens[0]?.toLowerCase()
    if (media !== target) continue
    let q = 1
    for (const param of tokens.slice(1)) {
      const [k, v] = param.split('=').map((s) => s.trim().toLowerCase())
      if (k === 'q' && v !== undefined) {
        const parsed = Number(v)
        if (!Number.isNaN(parsed)) q = Math.min(Math.max(parsed, 0), 1)
      }
    }
    if (!best.present || q > best.q) best = { present: true, q, order: i }
  }
  return best
}

function prefersMarkdown(accept: string) {
  if (!accept) return false
  const md = acceptQuality(accept, 'text/markdown')
  if (!md.present || md.q <= 0) return false
  const html = acceptQuality(accept, 'text/html')
  if (!html.present || html.q <= 0) return true
  return md.q > html.q || (md.q === html.q && md.order < html.order)
}

function markdownPath(pathname: string, accept: string) {
  if (pathname.endsWith('.md')) return `/md${pathname === '/index.md' ? '/index' : pathname.slice(0, -3)}`
  if (prefersMarkdown(accept)) return `/md${pathname === '/' ? '/index' : pathname.replace(/\/$/, '')}`
  return null
}

export function proxy(request: NextRequest) {
  const { pathname } = request.nextUrl
  if (pathname.startsWith('/usage/')) {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new NextResponse(null, { status: 405, headers: { allow: 'GET, HEAD', 'cache-control': 'no-store' } })
    }
    const feature = pathname.slice('/usage/'.length)
    const userAgent = request.headers.get('user-agent') ?? ''
    const validClient = userAgent.startsWith('WhatThePort/')
    return new NextResponse(null, {
      status: validClient && FEATURES.has(feature) ? 204 : 404,
      headers: { 'cache-control': 'no-store', 'x-content-type-options': 'nosniff' },
    })
  }

  // Proxy runs before Vercel's cache, so HTML and Markdown can share a URL.
  // Always include Vary: Accept so downstream caches never mix representations.
  const markdown = markdownPath(pathname, request.headers.get('accept') ?? '')
  const response = markdown ? NextResponse.rewrite(new URL(markdown, request.url)) : NextResponse.next()
  response.headers.set('Vary', 'Accept')
  return response
}

export const config = { matcher: ['/usage/:path*', '/', '/index.md', '/guides', '/guides.md', '/guides/:path*'] }
