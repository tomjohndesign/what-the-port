import Testing
@testable import WhatThePort

struct UpdateTimingTests {
    @Test func installsWhenNobodyIsAtTheMac() {
        let idle = UpdateTiming.idleThreshold
        // Someone is at the Mac: wait for the notification or for idle.
        #expect(!UpdateTiming.canInstall(idleFor: 30, screenLocked: false, appInUse: false))
        #expect(!UpdateTiming.canInstall(idleFor: idle - 1, screenLocked: false, appInUse: false))
        // Idle long enough, or locked: install.
        #expect(UpdateTiming.canInstall(idleFor: idle, screenLocked: false, appInUse: false))
        #expect(UpdateTiming.canInstall(idleFor: 0, screenLocked: true, appInUse: false))
        // Not while the popover, Settings or another window is open...
        #expect(!UpdateTiming.canInstall(idleFor: idle * 6, screenLocked: false, appInUse: true))
        // ...unless the screen is locked, so a window left open doesn't hold the update back.
        #expect(UpdateTiming.canInstall(idleFor: 0, screenLocked: true, appInUse: true))
    }
}
