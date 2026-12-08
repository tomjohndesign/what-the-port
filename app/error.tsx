'use client'

export default function Error({ reset }: { error: Error & { digest?: string }; reset: () => void }) {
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
        <h1 style={{ margin: '0 0 12px', fontSize: 26, fontWeight: 500, letterSpacing: '-0.02em' }}>
          Something went wrong.
        </h1>
        <p style={{ margin: '0 0 24px', color: '#ffffff8c', lineHeight: 1.55, fontSize: 15 }}>
          Try reloading this page. If it keeps happening, please let us know on GitHub.
        </p>
        <button
          type="button"
          onClick={reset}
          style={{
            padding: '10px 18px',
            borderRadius: 999,
            border: 0,
            backgroundColor: '#ffffff',
            color: '#0b0d12',
            fontSize: 14,
            fontWeight: 500,
            cursor: 'pointer',
          }}
        >
          Try again
        </button>
      </div>
    </main>
  )
}
