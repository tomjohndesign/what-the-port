import Link from 'next/link'

export default function NotFound() {
  return (
    <main
      style={{
        minHeight: '100vh',
        display: 'grid',
        placeItems: 'center',
        padding: '32px 24px',
        backgroundColor: '#0b0d12',
        color: '#f5f5f7',
        fontFamily: "'Geist', system-ui, sans-serif",
      }}
    >
      <div style={{ maxWidth: 420, textAlign: 'center' }}>
        <p style={{ margin: '0 0 8px', fontFamily: "'Geist Mono', ui-monospace, monospace", color: '#ffffff73', fontSize: 13 }}>
          404
        </p>
        <h1 style={{ margin: '0 0 12px', fontSize: 28, fontWeight: 500, letterSpacing: '-0.02em' }}>
          Nothing listening here.
        </h1>
        <p style={{ margin: '0 0 24px', color: '#ffffff8c', lineHeight: 1.55, fontSize: 15 }}>
          The page you asked for doesn’t exist. Head back to the overview or browse the macOS port guides.
        </p>
        <div style={{ display: 'flex', gap: 12, justifyContent: 'center', flexWrap: 'wrap' }}>
          <Link
            href="/"
            style={{
              padding: '10px 18px',
              borderRadius: 999,
              backgroundColor: '#ffffff',
              color: '#0b0d12',
              fontSize: 14,
              fontWeight: 500,
              textDecoration: 'none',
            }}
          >
            Back to WhatThePort
          </Link>
          <Link
            href="/guides"
            style={{
              padding: '10px 18px',
              borderRadius: 999,
              border: '1px solid #ffffff26',
              color: '#f5f5f7',
              fontSize: 14,
              fontWeight: 500,
              textDecoration: 'none',
            }}
          >
            Read guides
          </Link>
        </div>
      </div>
    </main>
  )
}
