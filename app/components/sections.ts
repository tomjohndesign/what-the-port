export const DOWNLOAD_URL = '/WhatThePort.dmg'
export const GITHUB_URL = 'https://github.com/tomjohndesign/what-the-port'
// Backlinks to the author's site carry a source so visits from here show up in its analytics.
export const AUTHOR_URL = 'https://www.tomjohn.design/?utm_source=whattheport'

// One entry per scroll step. `scene` is the room the laptop sits in while this
// section is on screen; `menu` is its label in the fake menu bar; `logo` is the
// logo colour that stands out against that room's (deliberately plain) top centre.
export const SECTIONS = [
  { id: 'servers', menu: 'Servers', scene: 'house', logo: 'dark' },
  { id: 'sessions', menu: 'Sessions', scene: 'coffee-shop', logo: 'light' },
  { id: 'leaks', menu: 'Leaks', scene: 'home-office', logo: 'light' },
  { id: 'clean-up', menu: 'Clean up', scene: 'coworking', logo: 'light' },
  { id: 'terminal', menu: 'Terminal', scene: 'tech-office', logo: 'light' },
  { id: 'translations', menu: 'Languages', scene: 'japanese-cafe', wallpaper: 'coffee-shop', logo: 'light' },
  // Cloud shares the Download section's room, so leaving it only lifts the lights.
  { id: 'cloud', menu: 'Cloud', scene: 'corporate-office', logo: 'light' },
  { id: 'get-it', menu: 'Download', scene: 'corporate-office', logo: 'light' },
] as const

export const LEAKS = 2
export const TERMINAL = 4
export const TRANSLATIONS = 5
export const CLOUD = 6
export const GET_IT = SECTIONS.length - 1
