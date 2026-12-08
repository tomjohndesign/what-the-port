'use client'

import { useCallback, useEffect, useRef, useState } from 'react'
import { track } from '@vercel/analytics'
import styles from './landing.module.css'
import { AppPopover, useDemo } from './App'
import { SectionCopy } from './Copy'
import { DotMatrix } from './DotMatrix'
import { DotGrid } from './icons'
import { Screen } from './Screen'
import { AUTHOR_URL, CLOUD, DOWNLOAD_URL, GET_IT, GITHUB_URL, SECTIONS, TERMINAL, TRANSLATIONS } from './sections'
import { useHeadlineLanguage } from './LanguageHeadline'
import { TerminalWindow } from './Terminal'
import { CloudScene, LID_SECONDS, applyCloudPhases, cloudPhases, inTheCloud, lidTarget } from './CloudLid'

// Scene geometry, in the 2560×1600 space the room photos and laptop were composed in (Paper boards 22–26).
const SCENE = { width: 2560, height: 1600 }
const SCREEN = { x: 624.2, y: 210.02, width: 1310.4, height: 819 }
const LID_TOP = 190
const LID_WIDTH = 1346.8
const LID_GUTTER = 32

const clamp = (value: number, min: number, max: number) => Math.min(Math.max(value, min), max)
const easeInOutCubic = (t: number) => (t < 0.5 ? 4 * t * t * t : 1 - (-2 * t + 2) ** 3 / 2)

// Each section holds still for most of its scroll distance, then moves quickly to the next.
const HOLD = 0.3
const transition = (fraction: number) => easeInOutCubic(clamp((fraction - HOLD) / (1 - 2 * HOLD), 0, 1))
// How many screen heights of scrolling each step to the next section takes. The steps
// into and out of Cloud get twice as long, so the lid closes and opens at a pace you
// can follow however fast you scroll, instead of snapping shut in a flick.
const STEPS = SECTIONS.slice(1).map((_, step) => (step + 1 === CLOUD || step === CLOUD ? 2 : 1))
// Where each section sits down the track, in screen heights.
const sectionAt = (index: number) => STEPS.slice(0, index).reduce((sum, length) => sum + length, 0)
const TRACK = sectionAt(SECTIONS.length - 1) + 1

/// Section progress (1.5 is halfway from the second section to the third) from how many
/// screen heights down the track you've scrolled.
function progressAt(screens: number) {
  let left = Math.max(screens, 0)
  for (let step = 0; step < STEPS.length; step++) {
    if (left < STEPS[step]) return step + left / STEPS[step]
    left -= STEPS[step]
  }
  return SECTIONS.length - 1
}

// The room behind follows the copy a beat later, so a section change reads as one wave.
const ROOM_LAG = 0.06
// The scene chases the scroll position rather than sticking to it, settling over about
// a third of a second, so a flick of the wheel eases out instead of stopping dead.
const SETTLE = 0.1

// Zoom from the viewport's height so narrowing the window crops the room instead of shrinking
// the laptop; only shrink once the lid itself would no longer fit across. Then pan to keep the
// screen centred without exposing the scene's edges.
function camera(vw: number, vh: number) {
  const fitsAcross = (vw - LID_GUTTER * 2) * (SCREEN.width / LID_WIDTH)
  const target = Math.min(vh * 0.72 * (SCREEN.width / SCREEN.height), 1500, fitsAcross)
  const scale = Math.max(target / SCREEN.width, vw / SCENE.width, vh / SCENE.height)
  const x = clamp(vw / 2 - (SCREEN.x + SCREEN.width / 2) * scale, vw - SCENE.width * scale, 0)
  const y = clamp(vh * 0.49 - (SCREEN.y + SCREEN.height / 2) * scale, vh - SCENE.height * scale, 0)
  return { x, y, scale }
}

function useGitHubStars() {
  const [stars, setStars] = useState<number | null>(null)
  useEffect(() => {
    fetch('https://api.github.com/repos/tomjohndesign/what-the-port')
      .then((res) => res.json())
      .then((data) => {
        if (typeof data.stargazers_count === 'number') setStars(data.stargazers_count)
      })
      .catch(() => {})
  }, [])
  return stars
}

function Brand({ dark = false }: { dark?: boolean }) {
  return (
    <a
      className={styles.brand}
      data-dark={dark}
      href="#"
      onClick={(event) => {
        event.preventDefault()
        window.scrollTo({ top: 0 })
      }}
    >
      <DotGrid size={30} state="currentColor" />
      WhatThePort
    </a>
  )
}

function DeskStage({ stars, enabled }: { stars: number | null; enabled: boolean }) {
  const trackRef = useRef<HTMLDivElement>(null)
  const stageRef = useRef<HTMLDivElement>(null)
  const sceneRef = useRef<HTMLDivElement>(null)
  const lidRef = useRef<HTMLDivElement>(null)
  const roomRefs = useRef<(HTMLDivElement | null)[]>([])
  const [active, setActive] = useState(0)

  useEffect(() => {
    if (!enabled) return
    const track = trackRef.current
    const stage = stageRef.current
    const scene = sceneRef.current
    if (!track || !stage || !scene) return
    const sections = Array.from(track.querySelectorAll<HTMLElement>('[data-section]'))
    const reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)')
    let frame = 0
    let shown = 0
    let last = 0
    // How far the lid has shut, which moves towards where the scroll says at no more than its top speed.
    let lid = 0

    const scrolled = () => progressAt(-track.getBoundingClientRect().top / window.innerHeight)

    const render = (progress: number, step = Infinity) => {
      const base = Math.floor(progress)
      const moving = transition(progress - base)
      const eased = base + moving

      // Headlines move on the eased curve. Each section gets its signed (--d) and absolute (--a)
      // distance from the middle; the CSS staggers, fades and blurs its parts from those.
      // Going into Cloud the lid folds shut, so the copy on it holds still and closes with it,
      // then moves on unseen once the lid is shut.
      const headline = eased > CLOUD - 1 && eased < CLOUD ? CLOUD - 1 : eased
      track.style.setProperty('--p', headline.toFixed(4))
      sections.forEach((section, index) => {
        const distance = headline - index
        section.style.setProperty('--d', distance.toFixed(4))
        section.style.setProperty('--a', Math.abs(distance).toFixed(4))
      })

      // Rooms only cross-fade; the scene itself never moves.
      roomRefs.current.forEach((room, index) => {
        if (!room) return
        const incoming = transition(progress - base - ROOM_LAG)
        room.style.opacity = (index <= base ? 1 : index === base + 1 ? incoming : 0).toFixed(3)
      })

      // The Cloud section closes the lid and raises the virtual one, on the scroll position.
      const wanted = lidTarget(progress)
      const reach = step / LID_SECONDS
      lid = reduceMotion.matches ? wanted : clamp(wanted, lid - reach, lid + reach)
      applyCloudPhases(scene, lidRef.current, cloudPhases(progress, lid))

      setActive(Math.round(progress))
    }

    const tick = (now: number) => {
      const target = scrolled()
      const step = Math.min(now - last, 64) / 1000
      last = now
      shown += (target - shown) * (1 - Math.exp(-step / SETTLE))
      // Jumps (a link to a section, a resize) land at once; so does everything with Reduce Motion.
      if (Math.abs(target - shown) < 0.0005 || Math.abs(target - shown) > 1.5 || reduceMotion.matches) shown = target
      render(shown, step)
      frame = shown === target && lid === lidTarget(shown) ? 0 : requestAnimationFrame(tick)
    }
    const update = () => {
      if (frame) return
      last = performance.now()
      frame = requestAnimationFrame(tick)
    }
    const layout = () => {
      const view = camera(window.innerWidth, window.innerHeight)
      scene.style.transform = `translate3d(${view.x}px, ${view.y}px, 0) scale(${view.scale})`
      stage.style.setProperty('--lid-top', `${view.y + LID_TOP * view.scale}px`)
      // The top bar lines up with the laptop screen's edges.
      scene.dataset.ready = 'true'
      cancelAnimationFrame(frame)
      frame = 0
      shown = scrolled()
      render(shown)
    }
    const onScroll = update

    layout()
    window.addEventListener('scroll', onScroll, { passive: true })
    window.addEventListener('resize', layout)
    return () => {
      cancelAnimationFrame(frame)
      window.removeEventListener('scroll', onScroll)
      window.removeEventListener('resize', layout)
    }
  }, [enabled])

  const navigate = useCallback((index: number, instant = false) => {
    const track = trackRef.current
    if (!track) return
    const top = track.getBoundingClientRect().top + window.scrollY + sectionAt(index) * window.innerHeight
    const reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches
    window.scrollTo({ top, behavior: reduce || instant ? 'auto' : 'smooth' })
  }, [])

  // Links like /#terminal scroll the page to that section.
  useEffect(() => {
    const follow = (instant: boolean) => {
      const index = SECTIONS.findIndex((section) => `#${section.id}` === window.location.hash)
      // The laptop scene is hidden in the stacked phone layout.
      if (index >= 0 && trackRef.current?.offsetParent) navigate(index, instant)
    }
    follow(true)
    const onHashChange = () => follow(false)
    window.addEventListener('hashchange', onHashChange)
    return () => window.removeEventListener('hashchange', onHashChange)
  }, [navigate])

  return (
    <div ref={trackRef} className={styles.track} style={{ height: `${TRACK * 100}vh` }}>
      <div ref={stageRef} className={styles.stage}>
        <div ref={sceneRef} className={styles.scene}>
          {SECTIONS.map((section, index) => (
            <div
              key={section.id}
              ref={(el) => {
                roomRefs.current[index] = el
              }}
              className={styles.room}
              style={{ backgroundImage: `url(/scenes/${section.scene}.jpg)`, opacity: index === 0 ? 1 : 0 }}
            />
          ))}
          <div className={styles.contactShadow} />
          <div className={styles.laptopBase} />
          <div className={styles.closedLid} />
          {/* Under the lid while open; elevated & interactive once the lid folds shut in Cloud. */}
          <CloudScene active={active === CLOUD} />
          <div ref={lidRef} className={styles.lid}>
            <div className={styles.lidFace}>
              <div className={styles.screenMask}>
                <Screen active={active} stars={stars} onNavigate={navigate} />
              </div>
              <div className={styles.lidSleep} />
              <div className={styles.camera} />
              <div className={styles.glare} />
            </div>
            <div className={styles.lidBack} />
            <div className={styles.lidEdge} data-edge="top" />
            <div className={styles.lidEdge} data-edge="left" />
            <div className={styles.lidEdge} data-edge="right" />
          </div>
        </div>
        <div className={styles.brandSlot}>
          <Brand dark={SECTIONS[active].logo === 'dark'} />
        </div>
      </div>
    </div>
  )
}

function StandalonePopover({ section, zoom }: { section: number; zoom: number }) {
  const demo = useDemo(section)
  const language = useHeadlineLanguage()
  return (
    <div style={{ zoom }}>
      {section === CLOUD ? (
        <AppPopover demo={{ ...demo, running: inTheCloud(demo.running) }} cloud="working" />
      ) : (
        <AppPopover demo={demo} language={section === TRANSLATIONS ? language : 'en'} />
      )}
    </div>
  )
}

// Below ~900px wide the laptop would be too small to read, so each section
// stacks its copy above a working popover, set on that section's wallpaper.
function StackedPage({ stars, enabled }: { stars: number | null; enabled: boolean }) {
  const cardRef = useRef<HTMLDivElement>(null)
  const [zoom, setZoom] = useState(1)

  useEffect(() => {
    if (!enabled) return
    const card = cardRef.current
    if (!card) return
    const observer = new ResizeObserver(([entry]) => setZoom(Math.min(1, (entry.contentRect.width - 32) / 400)))
    observer.observe(card)
    return () => observer.disconnect()
  }, [enabled])

  return (
    <div className={styles.stacked}>
      <Brand />
      {SECTIONS.map((section, index) => (
        <section key={section.id} className={styles.stackedSection}>
          <SectionCopy index={index} stars={stars} />
          <div
            ref={index === 0 ? cardRef : undefined}
            className={styles.peek}
            style={{ backgroundImage: `linear-gradient(#05080c33, #05080c33), url(/${index === TRANSLATIONS ? 'scenes' : 'wallpapers'}/${section.scene}.jpg)` }}
          >
            {index === GET_IT ? (
              <DotMatrix size={160} />
            ) : index === TERMINAL ? (
              <div style={{ zoom: Math.min(1, zoom * (400 / 500)) }}>
                <TerminalWindow />
              </div>
            ) : (
              <StandalonePopover section={index} zoom={zoom} />
            )}
          </div>
        </section>
      ))}
    </div>
  )
}

// Slides up over the page once you reach the bottom, without adding any height.
function Footer({ mode }: { mode: 'ssr' | 'desk' | 'small' }) {
  const [visible, setVisible] = useState(false)

  useEffect(() => {
    const update = () => {
      const scrollHeight = document.documentElement.scrollHeight
      // Never show the bottom footer before the active layout has rendered full height.
      if (scrollHeight <= window.innerHeight + 4) {
        setVisible(false)
        return
      }
      const bottom = window.scrollY + window.innerHeight
      setVisible(bottom >= scrollHeight - 4)
    }
    update()
    const observer = new ResizeObserver(update)
    observer.observe(document.documentElement)
    window.addEventListener('scroll', update, { passive: true })
    window.addEventListener('resize', update)
    return () => {
      observer.disconnect()
      window.removeEventListener('scroll', update)
      window.removeEventListener('resize', update)
    }
  }, [mode])

  return (
    <footer className={styles.footer} data-visible={visible}>
      <div className={styles.footerInner}>
        <span className={styles.footerBrand}>
          <DotGrid size={22} />
          WhatThePort
        </span>
        <span className={styles.footerMeta}>
          Free and open source · Made by{' '}
          <a href={AUTHOR_URL} target="_blank" rel="noopener">
            Tomjohn
          </a>
        </span>
        <nav className={styles.footerLinks} aria-label="Footer">
          <a href={DOWNLOAD_URL} download onClick={() => track('Download', { location: 'footer' })}>
            Download <span aria-hidden="true">↗</span>
          </a>
          <a href="/guides">Guides</a>
          <a href={GITHUB_URL} target="_blank" rel="noopener noreferrer">
            GitHub <span aria-hidden="true">↗</span>
          </a>
          <a href={AUTHOR_URL} target="_blank" rel="noopener">
            tomjohn.design <span aria-hidden="true">↗</span>
          </a>
        </nav>
      </div>
    </footer>
  )
}

const SMALL_MEDIA = '(max-width: 899px), (max-aspect-ratio: 1/1)'

function useLayoutMode(): 'ssr' | 'desk' | 'small' {
  const [mode, setMode] = useState<'ssr' | 'desk' | 'small'>('ssr')
  useEffect(() => {
    const query = window.matchMedia(SMALL_MEDIA)
    const sync = () => setMode(query.matches ? 'small' : 'desk')
    sync()
    query.addEventListener('change', sync)
    return () => query.removeEventListener('change', sync)
  }, [])
  return mode
}

export default function Landing() {
  const stars = useGitHubStars()
  const mode = useLayoutMode()
  // Render both layouts on SSR so CSS shows the right one immediately on mobile
  // and without JavaScript; once hydrated, unmount the inactive tree.
  return (
    <main className={styles.landing}>
      {mode !== 'small' && (
        <div className={styles.desk}>
          <DeskStage stars={stars} enabled={mode === 'desk'} />
        </div>
      )}
      {mode !== 'desk' && (
        <div className={styles.small}>
          <StackedPage stars={stars} enabled={mode === 'small'} />
        </div>
      )}
      <Footer mode={mode} />
    </main>
  )
}
