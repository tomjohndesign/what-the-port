'use client'

import type { CSSProperties } from 'react'
import styles from './landing.module.css'
import cloudStyles from './cloud.module.css'
import { AppPopover, useDemo } from './App'
import { SectionCopy } from './Copy'
import { DotGrid } from './icons'
import { CLOUD } from './sections'
import type { Server } from './servers'

// The Cloud section's scene: scrolling into it closes the laptop's lid and the
// room's lights go down, then a ghost of the open lid rises from the hinge,
// the virtual machine the sessions now work in. Scrolling on opens the lid
// again. Everything here is in the room's 2560×1600 space, inside the scene,
// and driven by CSS variables that Landing sets from the scroll position.

const clamp = (value: number, min: number, max: number) => Math.min(Math.max(value, min), max)
const ease = (x: number) => (x < 0.5 ? 4 * x * x * x : 1 - (-2 * x + 2) ** 3 / 2)
// The lid folds all the way flat onto the base before the drawn closed lid takes over.
const FOLDED = 90
// Where the lid finishes folding, as a share of how far it has shut; it hands over to the
// drawn closed lid only after that, so it never fades while it's still tilted.
const FLAT = 0.9
// The viewpoint for the fold, worked out so that the lid folded flat lands exactly on the
// closed lid drawn to the photo: hinge to front edge, and as wide as the photo's at the front.
const PERSPECTIVE = '4939px'
const PERSPECTIVE_ORIGIN = '1296px -541px'

/// How far into the Cloud section the scroll is: 0 outside it, 1 at its middle.
function cloudProgress(progress: number) {
  const enter = clamp((progress - (CLOUD - 0.7)) / 0.7, 0, 1)
  const leave = clamp((CLOUD + 0.95 - progress) / 0.6, 0, 1)
  return Math.min(enter, leave)
}

/// How far the scroll says the lid should have shut, from 0 (open) to 1 (shut), before easing.
export const lidTarget = (progress: number) => clamp(cloudProgress(progress) / 0.6, 0, 1)

// The lid's top speed: however fast you scroll, it takes at least this long to shut or
// open all the way, catching up with the scroll at that pace when you flick past.
export const LID_SECONDS = 0.9

/// How far each part of the effect has got, from the (smoothed) scroll progress and
/// how far the lid has got (which can trail the scroll; see LID_SECONDS).
export function cloudPhases(progress: number, shut = lidTarget(progress)) {
  const c = cloudProgress(progress)
  const fold = ease(clamp(shut / FLAT, 0, 1))
  // The virtual screen takes the real one's place as it goes: it fades in once the
  // lid folds past 45°, and on the way out fades as the lid comes back up through 45°.
  const angle = FOLDED * fold
  const fill = ease(clamp((angle - 45) / (FOLDED - 45), 0, 1))
  // Its outline draws up from the hinge alongside.
  const rise = ease(clamp((c - 0.35) / 0.35, 0, 1))
  // Every part eases in and out of its range, so nothing starts or stops abruptly.
  const edges = ease(clamp((c - 0.58) / 0.2, 0, 1))
  return {
    fold,
    closed: ease(clamp((shut - FLAT) / (1 - FLAT), 0, 1)),
    sleep: ease(clamp((fold - 0.45) / 0.4, 0, 1)),
    dim: ease(clamp((c - 0.05) / 0.6, 0, 1)),
    edges,
    rise,
    fill,
    traced: ease(clamp((rise - 0.9) / 0.1, 0, 1)),
    light: 0.25 * edges + 0.2 * rise + 0.55 * fill,
  }
}

export type CloudPhases = ReturnType<typeof cloudPhases>

/// The virtual lid: the real lid's place in the room, trimmed to sit exactly
/// on the closed laptop's top edge (y 1048, x 610 to 1950), with square
/// bottom corners so that edge cuts it off cleanly.
const LID = { x: 610, y: 190, width: 1340, height: 858, radius: 20 }
// Round top corners, square bottom ones.
const PERIMETER = 2 * (LID.width + LID.height) - (4 - Math.PI) * LID.radius
const LID_OUTLINE = (() => {
  const { x, y, width: w, height: h, radius: r } = LID
  return `M${x + r} ${y} H${x + w - r} A${r} ${r} 0 0 1 ${x + w} ${y + r} V${y + h} H${x} V${y + r} A${r} ${r} 0 0 1 ${x + r} ${y} Z`
})()
const CLOSED_OUTLINE = 'M610 1048 L1950 1048 L1966 1071 L2089 1382 L2093 1410 L2066 1436 L494 1438 L466 1416 L463 1382 L596 1074 Z'
const OUTLINE_LENGTH = 2 * 1340 + 2 * 350 + 1572 + 120
// Half the bottom, the side, the top corner and half the top.
const HALF = LID.width + LID.height - 2 * LID.radius + (Math.PI / 2) * LID.radius

/// One half of the virtual lid's outline, from the middle of the hinge up one
/// side to the middle of the top, so the two halves draw it upward.
function half(side: 1 | -1) {
  const { x, y, width, height, radius: r } = LID
  const mid = x + width / 2, bottom = y + height, edge = side > 0 ? x + width : x
  const sweep = side > 0 ? 0 : 1
  return `M${mid} ${bottom} L${edge} ${bottom} L${edge} ${y + r} A${r} ${r} 0 0 ${sweep} ${edge - side * r} ${y} L${mid} ${y}`
}

const v = (name: keyof CloudPhases) => `var(--c-${name}, 0)`

/// :6006 leaks in the demo; on the virtual machine both sessions are healthy and working.
export function inTheCloud(servers: Server[]): Server[] {
  return servers
    .filter((server) => server.port === '3000' || server.port === '6006')
    .map((server) =>
      server.port === '6006'
        ? {
            ...server,
            status: 'on',
            memory: 640,
            cpu: 8,
            chart: 'steady',
            spark: 'M0 12 L4 12.5 L8 11 L12 12 L16 10.5 L20 11 L24 10 L28 10.5 L32 9.5 L36 10 L40 9 L44 9.5',
            context: { agent: 'claude', text: 'design system · up 2h' },
            lines: (l) => ({ context: `design system · ${l.format('up %@', l.duration(160, true))}`, running: l.duration(160) }),
            working: true,
          }
        : { ...server, working: true },
    )
}

function VirtualScreen() {
  const demo = useDemo(CLOUD)
  return (
    <div className={styles.screen} style={{ backgroundColor: 'transparent' }}>
      <div className={cloudStyles.virtualCopy}>
        <SectionCopy index={CLOUD} stars={null} />
      </div>
      <div className={styles.popoverShell} data-open>
        <AppPopover demo={{ ...demo, running: inTheCloud(demo.running) }} cloud="working" />
      </div>
    </div>
  )
}

/// Lights down, the closed laptop's glowing edges and logo, and the virtual lid.
export function CloudScene({ active = false }: { active?: boolean }) {
  const { x, y, width, height, radius } = LID
  return (
    <section
      id="cloud"
      aria-label="Cloud hand-over"
      className={cloudStyles.cloudScene}
      data-cloud-scene=""
      data-animating={active}
    >
      <div className={cloudStyles.cloudDim} style={{ opacity: `calc(${v('dim')} * 0.84)` }} aria-hidden="true" />
      <div className={cloudStyles.cloudLight} style={{ opacity: v('light') }} aria-hidden="true" />

      {/* WhatThePort's logo on the closed lid, lying flat on it. */}
      <div className={cloudStyles.lidLogo} style={{ opacity: v('edges') }} aria-hidden="true">
        <DotGrid size={128} state="currentColor" />
      </div>

      {/* The virtual lid: faint glass, then its screen fading in with the scroll. */}
      <div
        className={cloudStyles.virtualLid}
        style={{ left: x, top: y, width, height, borderRadius: `${radius}px ${radius}px 0 0`, ['--rise' as string]: v('rise') } as CSSProperties}
      >
        <div className={cloudStyles.virtualScreen} style={{ opacity: `calc(${v('fill')} * 0.92)` }}>
          <VirtualScreen />
        </div>
        <div className={cloudStyles.virtualLines} style={{ opacity: `calc(${v('rise')} * 0.45)` }} aria-hidden="true" />
      </div>

      <svg className={cloudStyles.cloudLines} width={2560} height={1600} viewBox="0 0 2560 1600" aria-hidden="true">
        <defs>
          <filter id="cloudGlow" x="-10%" y="-10%" width="120%" height="120%">
            <feGaussianBlur stdDeviation="7" result="blur" />
            <feMerge><feMergeNode in="blur" /><feMergeNode in="blur" /><feMergeNode in="SourceGraphic" /></feMerge>
          </filter>
        </defs>
        {/* The closed laptop's glowing edges, with light running round them. */}
        <g style={{ opacity: v('edges') }} filter="url(#cloudGlow)">
          <path d={CLOSED_OUTLINE} fill="none" stroke="rgb(205 218 255 / 0.6)" strokeWidth={2.2} strokeLinejoin="round" />
          <path d={CLOSED_OUTLINE} className={cloudStyles.cloudShimmer} fill="none" stroke="#f4f6ff" strokeWidth={3.4} strokeLinecap="round" strokeLinejoin="round"
                style={{ strokeDasharray: `260 ${OUTLINE_LENGTH - 260}`, ['--length' as string]: `${OUTLINE_LENGTH}px` }} />
        </g>
        {/* The virtual lid's outline rising from the hinge, then a highlight running round it. */}
        <g filter="url(#cloudGlow)">
          {([1, -1] as const).map((side) => (
            <path key={side} d={half(side)} fill="none" stroke="rgb(205 218 255 / 0.7)" strokeWidth={2.2} strokeLinecap="round"
                  style={{ strokeDasharray: HALF, strokeDashoffset: `calc(${HALF}px * (1 - ${v('rise')}))` }} />
          ))}
          <path d={LID_OUTLINE} className={cloudStyles.cloudShimmer} fill="none" stroke="#f4f6ff" strokeWidth={3.4} strokeLinecap="round"
                style={{ opacity: v('traced'), strokeDasharray: `240 ${PERIMETER - 240}`, ['--length' as string]: `${PERIMETER}px` }} />
          <path d={LID_OUTLINE} className={cloudStyles.cloudShimmer} fill="none" stroke="#f4f6ff" strokeWidth={2.4} strokeLinecap="round"
                style={{ opacity: `calc(${v('traced')} * 0.6)`, strokeDasharray: `120 ${PERIMETER - 120}`, ['--length' as string]: `${PERIMETER}px`, animationDelay: '-2.2s' }} />
        </g>
      </svg>
    </section>
  )
}

/// Writes the phases onto the scene for the CSS above to read.
export function applyCloudPhases(scene: HTMLElement, lid: HTMLElement | null, phases: CloudPhases) {
  for (const [name, value] of Object.entries(phases)) scene.style.setProperty(`--c-${name}`, value.toFixed(4))
  // Only elevate and enable interaction on the Cloud scene once the lid has
  // actually folded flat, so fast scrolling never jumps .cloudDim in front of
  // a still-folding lid.
  const closed = phases.closed >= 0.99
  const cloudScene = scene.querySelector<HTMLElement>('[data-cloud-scene]')
  if (cloudScene) cloudScene.dataset.interactive = closed ? 'true' : 'false'
  if (!lid) return
  if (phases.fold > 0) {
    // Folds forward on its hinge until it lies flat, then gives way to the closed lid drawn on the deck.
    lid.style.transform = `rotateX(${(-FOLDED * phases.fold).toFixed(2)}deg)`
    lid.style.transformStyle = 'preserve-3d'
    lid.style.pointerEvents = phases.fold > 0.5 ? 'none' : ''
    lid.style.visibility = closed ? 'hidden' : ''
    // Faded on its parts rather than on the lid itself, since opacity on the lid
    // would flatten it and lose the edges' depth just as they come into view.
    lid.style.setProperty('--lid-fade', (1 - phases.closed).toFixed(3))
    scene.style.perspective = PERSPECTIVE
    scene.style.perspectiveOrigin = PERSPECTIVE_ORIGIN
  } else {
    lid.style.transform = ''
    lid.style.transformStyle = ''
    lid.style.pointerEvents = ''
    lid.style.visibility = ''
    lid.style.removeProperty('--lid-fade')
    scene.style.perspective = ''
  }
}
