import CryptoKit
import Foundation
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

    @Test func urgentUpdatesInstallWithinMinutes() {
        func canInstall(waited: TimeInterval = 0, idleFor: TimeInterval = 0, screenLocked: Bool = false,
                        appInUse: Bool = false, handingOver: Bool = false) -> Bool {
            UpdateTiming.canInstallUrgent(waited: waited, idleFor: idleFor, screenLocked: screenLocked,
                                          appInUse: appInUse, handingOver: handingOver)
        }
        // Straight away when none of the app's windows is open, even with someone at the Mac.
        #expect(canInstall())
        // An open window gets a short wait: until its owner pauses, or the limit.
        #expect(!canInstall(appInUse: true))
        #expect(!canInstall(waited: UpdateTiming.urgentLimit - 1, idleFor: UpdateTiming.urgentIdleThreshold - 1, appInUse: true))
        #expect(canInstall(idleFor: UpdateTiming.urgentIdleThreshold, appInUse: true))
        #expect(canInstall(waited: UpdateTiming.urgentLimit, appInUse: true))
        #expect(canInstall(screenLocked: true, appInUse: true))
        // Nothing interrupts a hand-over.
        #expect(!canInstall(waited: 3600, idleFor: 3600, screenLocked: true, handingOver: true))
    }

    @Test func findsUrgentReleasesOnlyInSignedFeeds() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        func feed(_ marker: String) throws -> Data {
            let content = Data("""
            <?xml version="1.0" standalone="yes"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
                <channel><item><sparkle:version>70</sparkle:version>\(marker)</item></channel>
            </rss>
            """.utf8)
            let signature = try key.signature(for: content).base64EncodedString()
            return content + Data("<!-- sparkle-signatures:\nedSignature: \(signature)\nlength: \(content.count)\n-->\n".utf8)
        }
        let urgent = try feed(#"<sparkle:criticalUpdate sparkle:version="68"></sparkle:criticalUpdate>"#)
        // Copies older than the last urgent build need it, even behind an ordinary release.
        #expect(UpdateFeed.hasUrgentRelease(after: "67", in: urgent, publicKey: publicKey))
        #expect(UpdateFeed.hasUrgentRelease(after: "9", in: urgent, publicKey: publicKey))
        #expect(!UpdateFeed.hasUrgentRelease(after: "68", in: urgent, publicKey: publicKey))
        #expect(!UpdateFeed.hasUrgentRelease(after: "67", in: try feed(""), publicKey: publicKey))
        // An edited, unsigned or differently signed feed says nothing.
        let edited = Data(String(decoding: urgent, as: UTF8.self).replacingOccurrences(of: "\"68\"", with: "\"99\"").utf8)
        #expect(!UpdateFeed.hasUrgentRelease(after: "67", in: edited, publicKey: publicKey))
        let unsigned = urgent[..<(try #require(urgent.range(of: Data("<!-- sparkle-signatures".utf8)))).lowerBound]
        #expect(!UpdateFeed.hasUrgentRelease(after: "67", in: Data(unsigned), publicKey: publicKey))
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(!UpdateFeed.hasUrgentRelease(after: "67", in: urgent, publicKey: other))
    }
}
