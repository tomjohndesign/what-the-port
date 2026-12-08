import { markdownDocs, markdownResponse } from '@/lib/markdown-docs'

// Markdown copies of each page. proxy.ts rewrites /index.md, /guides.md and
// /guides/<slug>.md here, and so do requests that ask for text/markdown.

export const dynamicParams = false

export function generateStaticParams() {
  return Array.from(markdownDocs().keys()).map((key) => ({ path: key.split('/') }))
}

export async function GET(_request: Request, { params }: { params: Promise<{ path: string[] }> }) {
  const { path } = await params
  const doc = markdownDocs().get(path.join('/'))
  if (!doc) {
    return new Response('Not Found\n', {
      status: 404,
      headers: { 'content-type': 'text/plain; charset=utf-8', 'x-content-type-options': 'nosniff' },
    })
  }
  return markdownResponse(doc.markdown + '\n', doc.canonical)
}
