// Writes the cloud hand-over sounds into the app's resources.
//
//   node WhatThePort/scripts/make-cloud-sounds.mjs
//
// Both are synthesized here, so there's nothing to license: three bright
// glassy tones from an E major chord, like a confirmation. Leaving climbs
// the chord (E G# B); coming back drops a fifth and lands on the third
// (B E G#), so the two are told apart by ear.
import { writeFileSync, mkdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const RATE = 48000
const out = join(dirname(fileURLToPath(import.meta.url)), '../Sources/WhatThePort/Resources/Sounds')

/// A bright, glassy tone: a clean fundamental, a little octave and twelfth,
/// and a quick high "ting" that gives it its edge.
function bell(buffer, start, frequency, gain, decay) {
  const partials = [[1, 1], [2.0, 0.22], [3.0, 0.07], [5.4, 0.06]]
  const first = Math.round(start * RATE)
  for (let i = first; i < buffer.length; i++) {
    const t = (i - first) / RATE
    const attack = Math.min(1, t / 0.003)
    let sample = 0
    for (const [ratio, level] of partials) {
      // Higher partials fade faster, as on a real bell.
      sample += level * Math.sin(2 * Math.PI * frequency * ratio * t) * Math.exp(-t * decay * ratio ** 1.1)
    }
    buffer[i] += gain * attack * sample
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

const E6 = 1318.51
const GS6 = 1661.22
const B6 = 1975.53
const B5 = 987.77
const STEP = 0.085

mkdirSync(out, { recursive: true })
writeFileSync(join(out, 'cloud-leave.wav'), wav(render(1.0, (buffer) => {
  bell(buffer, 0, E6, 0.5, 9)
  bell(buffer, STEP, GS6, 0.45, 9)
  bell(buffer, STEP * 2, B6, 0.5, 5)
})))
writeFileSync(join(out, 'cloud-return.wav'), wav(render(1.0, (buffer) => {
  bell(buffer, 0, B6, 0.42, 9)
  bell(buffer, STEP, E6, 0.5, 9)
  bell(buffer, STEP * 2, GS6, 0.5, 5)
  bell(buffer, STEP * 2, B5, 0.18, 5) // a soft fifth under the landing note
})))
console.log(`Wrote cloud-leave.wav and cloud-return.wav to ${out}`)
