// Writes the cloud hand-over sounds into the app's resources.
//
//   node WhatThePort/scripts/make-cloud-sounds.mjs
//
// Both are synthesized here, so there's nothing to license: two soft bell
// notes a fifth apart over a breath of filtered noise. Leaving rises (the
// work goes up to the cloud); coming back falls.
import { writeFileSync, mkdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const RATE = 48000
const out = join(dirname(fileURLToPath(import.meta.url)), '../Sources/WhatThePort/Resources/Sounds')

// Deterministic noise, so the files only change when this script does.
let seed = 7
const noise = () => ((seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x3fffffff) - 1

/// A soft bell: a few inharmonic partials with a quick attack and a long tail.
function bell(buffer, start, frequency, gain, decay) {
  const partials = [[1, 1], [2.0, 0.28], [3.01, 0.12], [4.17, 0.05]]
  const first = Math.round(start * RATE)
  for (let i = first; i < buffer.length; i++) {
    const t = (i - first) / RATE
    const attack = Math.min(1, t / 0.006)
    let sample = 0
    for (const [ratio, level] of partials) {
      // Higher partials fade faster, as on a real bell.
      sample += level * Math.sin(2 * Math.PI * frequency * ratio * t) * Math.exp(-t * decay * ratio ** 0.7)
    }
    buffer[i] += gain * attack * sample
  }
}

/// Air moving: band-limited noise whose brightness sweeps up or down.
function breath(buffer, start, length, gain, rising) {
  const first = Math.round(start * RATE)
  const count = Math.round(length * RATE)
  let low = 0
  let band = 0
  for (let n = 0; n < count && first + n < buffer.length; n++) {
    const p = n / count
    const sweep = rising ? p : 1 - p
    // A simple one-pole low-pass, minus a slower one, leaves a moving band.
    const cutoff = 0.08 + 0.4 * sweep
    low += cutoff * (noise() - low)
    band += 0.12 * (low - band)
    const envelope = Math.sin(Math.PI * p) ** 2
    buffer[first + n] += gain * envelope * (low - band)
  }
}

function render(length, draw) {
  const buffer = new Float64Array(Math.round(length * RATE))
  draw(buffer)
  // Normalize to -3 dBFS with a short fade at the end so nothing clicks.
  const peak = buffer.reduce((max, value) => Math.max(max, Math.abs(value)), 0)
  const fade = Math.round(0.05 * RATE)
  return buffer.map((value, i) => {
    const tail = Math.min(1, (buffer.length - i) / fade)
    return (value / peak) * 0.708 * tail
  })
}

function wav(samples) {
  const data = Buffer.alloc(samples.length * 2)
  samples.forEach((value, i) => data.writeInt16LE(Math.round(Math.max(-1, Math.min(1, value)) * 32767), i * 2))
  const header = Buffer.alloc(44)
  header.write('RIFF', 0)
  header.writeUInt32LE(36 + data.length, 4)
  header.write('WAVE', 8)
  header.write('fmt ', 12)
  header.writeUInt32LE(16, 16)
  header.writeUInt16LE(1, 20) // PCM
  header.writeUInt16LE(1, 22) // mono
  header.writeUInt32LE(RATE, 24)
  header.writeUInt32LE(RATE * 2, 28)
  header.writeUInt16LE(2, 32)
  header.writeUInt16LE(16, 34)
  header.write('data', 36)
  header.writeUInt32LE(data.length, 40)
  return Buffer.concat([header, data])
}

const E5 = 659.25
const B5 = 987.77

mkdirSync(out, { recursive: true })
writeFileSync(join(out, 'cloud-leave.wav'), wav(render(1.1, (buffer) => {
  breath(buffer, 0, 0.5, 0.35, true)
  bell(buffer, 0.06, E5, 0.55, 6)
  bell(buffer, 0.2, B5, 0.5, 5)
})))
writeFileSync(join(out, 'cloud-return.wav'), wav(render(1.1, (buffer) => {
  breath(buffer, 0, 0.45, 0.3, false)
  bell(buffer, 0.04, B5, 0.45, 6)
  bell(buffer, 0.18, E5, 0.55, 5)
})))
console.log(`Wrote cloud-leave.wav and cloud-return.wav to ${out}`)
