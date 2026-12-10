internal import AppKit
internal import CoreGraphics
internal import CoreText
internal import CustomDump
internal import Foundation
internal import OrderedCollections
@testable import Relay
internal import SnapshotTestSupport
internal import SnapshotTesting
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private struct WireUsage: Decodable, Sendable {
    let windows: [RateLimitWindow]
    let ordinaryUsageAllowed: Bool?
    let observedAt: Date
    let signInExpiresAt: Date?
}

private struct RenderedBand: Equatable, Sendable {
    let minX: Int
    let maxX: Int
    let minY: Int
    let maxY: Int

    var width: Int { maxX - minX + 1 }
}

private struct PixelBuffer: Sendable {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(image: NSImage) throws {
        let resolvedImage = unsafe image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let cgImage = try #require(resolvedImage)
        let hasDimensions = cgImage.width > 0 && cgImage.height > 0
        try #require(hasDimensions)
        width = cgImage.width
        height = cgImage.height
        bytes = try OffscreenCanvas.rgba8Pixels(from: cgImage, gamut: .sRGB)
    }

    func isLit(x: Int, y: Int, threshold: UInt8 = 2) -> Bool {
        let offset = (y * width + x) * 4
        return bytes[offset] > threshold || bytes[offset + 1] > threshold || bytes[offset + 2] > threshold
    }

    func alphaPixelCount(xRange: Range<Int>, yRange: Range<Int>, threshold: UInt8 = 10) -> Int {
        let clampedX = max(0, xRange.lowerBound)..<min(width, xRange.upperBound)
        let clampedY = max(0, yRange.lowerBound)..<min(height, yRange.upperBound)
        return clampedY.reduce(0) { total, row in
            total + clampedX.count { column in bytes[(row * width + column) * 4 + 3] > threshold }
        }
    }

    func meterTrackBands(minimumRunWidth: Int, threshold: UInt8 = 2) -> [RenderedBand] {
        let matchingRows: [(y: Int, minX: Int, maxX: Int)] = (0..<height).compactMap { row in
            longestLitRun(inRow: row, threshold: threshold).flatMap { run in
                run.maxX - run.minX + 1 >= minimumRunWidth ? (row, run.minX, run.maxX) : nil
            }
        }
        return matchingRows.reduce(into: []) { bands, row in
            if let last = bands.last, row.y == last.maxY + 1 {
                bands[bands.count - 1] = RenderedBand(
                    minX: min(last.minX, row.minX),
                    maxX: max(last.maxX, row.maxX),
                    minY: last.minY,
                    maxY: row.y,
                )
            } else {
                bands.append(RenderedBand(minX: row.minX, maxX: row.maxX, minY: row.y, maxY: row.y))
            }
        }
    }

    func litVerticalBounds(xRange: Range<Int>, yRange: Range<Int>, threshold: UInt8 = 10) -> (minY: Int, maxY: Int)? {
        let clampedX = max(0, xRange.lowerBound)..<min(width, xRange.upperBound)
        let clampedY = max(0, yRange.lowerBound)..<min(height, yRange.upperBound)
        let litRows = clampedY.filter { row in
            clampedX.contains { column in isLit(x: column, y: row, threshold: threshold) }
        }
        return litRows.first.flatMap { first in litRows.last.map { last in (first, last) } }
    }

    private func longestLitRun(inRow row: Int, threshold: UInt8) -> (minX: Int, maxX: Int)? {
        (0..<width)
            .split { column in !isLit(x: column, y: row, threshold: threshold) }
            .max { lhs, rhs in lhs.count < rhs.count }
            .flatMap { run in
                run.first.flatMap { first in run.last.map { last in (first, last) } }
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct RelayAlignmentTests {
    @Test
    func accountUsageCodableRoundTripPreservesArrayWireFormatOrderAndBlockingReset() throws {
        let epoch = Date.testEpoch
        let weekly = try RateLimitWindow(kind: .weekly, percent: 62, resetsAt: epoch.addingTimeInterval(3 * 86_400))
        let secondary = try RateLimitWindow(kind: .secondaryWeekly, percent: 84, resetsAt: epoch.addingTimeInterval(10 * 86_400))
        let sonnet = try RateLimitWindow(kind: .model("Sonnet"), percent: 25, resetsAt: epoch.addingTimeInterval(2 * 86_400))
        let original = AccountUsage(
            windows: [weekly, secondary, sonnet],
            ordinaryUsageAllowed: true,
            observedAt: epoch,
            signInExpiresAt: epoch.addingTimeInterval(20 * 86_400),
        )

        let encoded = try JSONEncoder().encode(original)
        let wire = try JSONDecoder().decode(WireUsage.self, from: encoded)
        expectNoDifference(wire.windows, [weekly, secondary, sonnet])

        let decoded = try JSONDecoder().decode(AccountUsage.self, from: encoded)
        expectNoDifference(decoded, original)
        expectNoDifference(Array(decoded.windows.keys), [.weekly, .secondaryWeekly, .model("Sonnet")])
        expectNoDifference(decoded.weekly, weekly)
        expectNoDifference(decoded.windows[.secondaryWeekly], secondary)
        expectNoDifference(decoded.nextReset, sonnet.resetsAt)
        #expect(!decoded.isBlocked(at: epoch))

        let blockedSecondary = try RateLimitWindow(kind: .secondaryWeekly, percent: 100, resetsAt: epoch.addingTimeInterval(10 * 86_400))
        let secondaryBlockedUsage = AccountUsage(
            windows: [weekly, blockedSecondary],
            ordinaryUsageAllowed: true,
            observedAt: epoch,
            signInExpiresAt: nil,
        )
        #expect(secondaryBlockedUsage.isBlocked(at: epoch))
        expectNoDifference(secondaryBlockedUsage.blockingReset(at: epoch), blockedSecondary)

        let blockedPrimary = try RateLimitWindow(kind: .weekly, percent: 100, resetsAt: epoch.addingTimeInterval(3 * 86_400))
        let bothBlockedUsage = AccountUsage(
            windows: [blockedPrimary, blockedSecondary],
            ordinaryUsageAllowed: true,
            observedAt: epoch,
            signInExpiresAt: nil,
        )
        #expect(bothBlockedUsage.isBlocked(at: epoch))
        expectNoDifference(bothBlockedUsage.blockingReset(at: epoch), blockedSecondary)

        let expiredBlock = try RateLimitWindow(kind: .weekly, percent: 100, resetsAt: epoch.addingTimeInterval(-10))
        let unblockedUsage = AccountUsage(
            windows: [expiredBlock],
            ordinaryUsageAllowed: true,
            observedAt: epoch,
            signInExpiresAt: nil,
        )
        #expect(!unblockedUsage.isBlocked(at: epoch))

        let ordinaryDisallowed = AccountUsage(
            windows: [weekly],
            ordinaryUsageAllowed: false,
            observedAt: epoch,
            signInExpiresAt: nil,
        )
        #expect(ordinaryDisallowed.isBlocked(at: epoch))
        expectNoDifference(ordinaryDisallowed.blockingReset(at: epoch), weekly)
    }

    @Test
    func accountUsageDuplicateKeyResolutionAndRangeValidation() throws {
        let epoch = Date.testEpoch
        let earlyReset = epoch.addingTimeInterval(2 * 86_400)
        let lateReset = epoch.addingTimeInterval(5 * 86_400)

        let payload = """
            {
                "observedAt": \(epoch.timeIntervalSinceReferenceDate),
                "windows": [
                    { "kind": { "weekly": {} }, "percent": 32, "resetsAt": \(lateReset.timeIntervalSinceReferenceDate) },
                    { "kind": { "weekly": {} }, "percent": 88, "resetsAt": \(earlyReset.timeIntervalSinceReferenceDate) },
                    { "kind": { "model": { "_0": "Sonnet" } }, "percent": 60, "resetsAt": \(earlyReset.timeIntervalSinceReferenceDate) },
                    { "kind": { "model": { "_0": "Sonnet" } }, "percent": 60, "resetsAt": \(lateReset.timeIntervalSinceReferenceDate) }
                ]
            }
            """
        let decoded = try JSONDecoder().decode(AccountUsage.self, from: Data(payload.utf8))
        expectNoDifference(decoded.windows.count, 2)
        expectNoDifference(Array(decoded.windows.keys), [.weekly, .model("Sonnet")])
        expectNoDifference(decoded.windows[.weekly]?.percent, 88)
        expectNoDifference(decoded.windows[.model("Sonnet")]?.resetsAt, lateReset)

        let direct = try AccountUsage(
            windows: [
                RateLimitWindow(kind: .secondaryWeekly, percent: 40, resetsAt: earlyReset),
                RateLimitWindow(kind: .secondaryWeekly, percent: 100, resetsAt: lateReset),
            ],
            ordinaryUsageAllowed: nil,
            observedAt: epoch,
            signInExpiresAt: nil,
        )
        expectNoDifference(direct.windows.count, 1)
        expectNoDifference(direct.windows[.secondaryWeekly]?.percent, 100)
        #expect(direct.isBlocked(at: epoch))

        let negative = #expect(throws: AccountError.self) {
            _ = try RateLimitWindow(kind: .weekly, percent: -0.1, resetsAt: nil)
        }
        expectNoDifference(negative?.reason, .outOfRange)

        let overflow = #expect(throws: AccountError.self) {
            _ = try RateLimitWindow(kind: .weekly, percent: 100.1, resetsAt: nil)
        }
        expectNoDifference(overflow?.reason, .outOfRange)
    }

    @Test
    func codexProtocolDisambiguatesDistinctWeeklyWindowsAndHandlesBoundaryCases() throws {
        let epoch = Date.testEpoch
        let identity = try AccountIdentity(accountID: "user-1", organizationID: "org-1", email: "codex@example.com", plan: "pro")

        let distinctJSON = """
            {
                "accountId": "org-1",
                "ordinaryUsageAllowed": true,
                "rateLimits": {
                    "limitId": "codex",
                    "primary": { "usedPercent": 40, "windowDurationMins": 10080, "resetsAt": 1736294400 },
                    "secondary": { "usedPercent": 75, "windowDurationMins": 20160, "resetsAt": 1736899200 }
                }
            }
            """
        let distinctLimits = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(distinctJSON.utf8))
        let distinctUsage = try distinctLimits.usage(identity: identity, observedAt: epoch)
        expectNoDifference(Array(distinctUsage.windows.keys), [.weekly, .secondaryWeekly])
        expectNoDifference(distinctUsage.windows[.weekly]?.percent, 40)
        expectNoDifference(distinctUsage.windows[.secondaryWeekly]?.percent, 75)
        expectNoDifference(RateLimitKind.secondaryWeekly.name, "Secondary Weekly")

        let duplicateDurationJSON = """
            {
                "accountId": "org-1",
                "ordinaryUsageAllowed": true,
                "rateLimits": {
                    "limitId": "codex",
                    "primary": { "usedPercent": 35, "windowDurationMins": 10080, "resetsAt": 1736294400 },
                    "secondary": { "usedPercent": 82, "windowDurationMins": 10080, "resetsAt": 1736294400 }
                }
            }
            """
        let duplicateLimits = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(duplicateDurationJSON.utf8))
        let mergedUsage = try duplicateLimits.usage(identity: identity, observedAt: epoch)
        expectNoDifference(Array(mergedUsage.windows.keys), [.weekly])
        expectNoDifference(mergedUsage.windows[.weekly]?.percent, 82)

        let shortAndWeeklyJSON = """
            {
                "accountId": "org-1",
                "ordinaryUsageAllowed": true,
                "rateLimits": {
                    "limitId": "codex",
                    "primary": { "usedPercent": 90, "windowDurationMins": 300, "resetsAt": 1735707600 },
                    "secondary": { "usedPercent": 51, "windowDurationMins": 10080, "resetsAt": 1736294400 }
                }
            }
            """
        let filteredLimits = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(shortAndWeeklyJSON.utf8))
        let filteredUsage = try filteredLimits.usage(identity: identity, observedAt: epoch)
        expectNoDifference(Array(filteredUsage.windows.keys), [.weekly])
        expectNoDifference(filteredUsage.windows[.weekly]?.percent, 51)

        let shortOnlyJSON = """
            {
                "accountId": "org-1",
                "ordinaryUsageAllowed": true,
                "rateLimits": {
                    "limitId": "codex",
                    "primary": { "usedPercent": 90, "windowDurationMins": 300, "resetsAt": 1735707600 },
                    "secondary": { "usedPercent": 20, "windowDurationMins": 1440, "resetsAt": 1735776000 }
                }
            }
            """
        let shortOnlyLimits = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(shortOnlyJSON.utf8))
        let shortOnlyUsage = try shortOnlyLimits.usage(identity: identity, observedAt: epoch)
        #expect(shortOnlyUsage.windows.isEmpty)

        let wrongAccountJSON = """
            {
                "accountId": "org-other",
                "ordinaryUsageAllowed": true,
                "rateLimits": {
                    "limitId": "codex",
                    "primary": { "usedPercent": 40, "windowDurationMins": 10080, "resetsAt": 1736294400 }
                }
            }
            """
        let wrongAccountLimits = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(wrongAccountJSON.utf8))
        let mismatch = #expect(throws: AccountError.self) {
            _ = try wrongAccountLimits.usage(identity: identity, observedAt: epoch)
        }
        expectNoDifference(mismatch?.reason, .signInRequired(.otherAccount))
    }

    @Test
    func antigravityReadingOrdersBucketsFiltersDisabledAndDeduplicatesSafely() throws {
        let epoch = Date.testEpoch
        let statusLine = """
            {
                "email": "ag@example.com",
                "plan_tier": "pro",
                "quota": {
                    "3p-5h": { "remaining_fraction": 0.95, "reset_in_seconds": 3600 },
                    "gemini-weekly": { "remaining_fraction": 0.40, "reset_in_seconds": 86400 },
                    "Gemini weekly": { "remaining_fraction": 0.10, "reset_in_seconds": 86400 },
                    "3p-weekly": { "remaining_fraction": 0.30, "reset_time": "1970-01-01T00:00:00Z" },
                    "gemini-5h": { "remaining_fraction": 0.85, "reset_in_seconds": 1800 },
                    "disabled-bucket": { "remaining_fraction": 0.50, "disabled": true }
                }
            }
            """
        let reading = try #require(try AntigravityReading.decode(Data(statusLine.utf8), observedAt: epoch))
        expectNoDifference(
            Array(reading.usage.windows.keys),
            [
                .model("Gemini weekly"),
                .model("Gemini 5h"),
                .model("Claude and GPT weekly"),
                .model("Claude and GPT 5h"),
            ],
        )
        expectNoDifference(reading.usage.windows[.model("Gemini weekly")]?.percent, 90)
        expectNoDifference(reading.usage.windows[.model("Claude and GPT weekly")]?.resetsAt, nil)
    }

    @Test
    func rateLimitWindowFormattingCoversAllBucketsDeterministically() throws {
        let epoch = Date.testEpoch
        let past = try RateLimitWindow(kind: .weekly, percent: 100, resetsAt: epoch.addingTimeInterval(-5))
        #expect(past.hasReset(at: epoch))
        expectNoDifference(past.resetText(at: epoch), nil)
        expectNoDifference(past.reading(at: epoch), "Reset")

        let imminent = try RateLimitWindow(kind: .weekly, percent: 0.4, resetsAt: epoch.addingTimeInterval(30))
        expectNoDifference(imminent.resetText(at: epoch), "<1m")
        expectNoDifference(imminent.reading(at: epoch), "<1%\(readingSeparator)<1m")

        let zeroNoReset = try RateLimitWindow(kind: .weekly, percent: 0, resetsAt: nil)
        expectNoDifference(zeroNoReset.reading(at: epoch), "0%")

        let zeroWithReset = try RateLimitWindow(kind: .weekly, percent: 0, resetsAt: epoch.addingTimeInterval(30))
        expectNoDifference(zeroWithReset.reading(at: epoch), "<1m")

        let hoursOut = try RateLimitWindow(kind: .weekly, percent: 62.9, resetsAt: epoch.addingTimeInterval(3 * 3_600 + 15 * 60))
        let hoursText = try #require(hoursOut.resetText(at: epoch))
        #expect(!hoursText.isEmpty)
        expectNoDifference(hoursOut.reading(at: epoch), "62%\(readingSeparator)\(hoursText)")

        let daysOut = try RateLimitWindow(kind: .weekly, percent: 50, resetsAt: epoch.addingTimeInterval(3 * 86_400))
        let hasDaysText = daysOut.resetText(at: epoch) != nil
        #expect(hasDaysText)

        let farOut = try RateLimitWindow(kind: .weekly, percent: 50, resetsAt: epoch.addingTimeInterval(14 * 86_400))
        let hasFarText = farOut.resetText(at: epoch) != nil
        #expect(hasFarText)
    }

    @Test
    func antigravityObservationTracksAndRestoresJSONValueSettingsWithoutLoss() async throws {
        try await withTemporaryDirectory { root in
            let home = root.appending(path: "home", directoryHint: .isDirectory)
            let state = root.appending(path: "state", directoryHint: .isDirectory)
            let helper = root.appending(path: "relay-antigravity-capture")
            try FileManager.default.createDirectory(at: home.appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory), withIntermediateDirectories: true)
            let created = FileManager.default.createFile(
                atPath: helper.path(percentEncoded: false),
                contents: Data("#!/bin/sh\n".utf8),
                attributes: [.posixPermissions: 0o700],
            )
            try #require(created)

            let locations = FileLocations(home: home, stateDirectory: state)
            let observation = AntigravityObservation(locations: locations, helper: helper)
            let settingsFile = home.appending(path: ".gemini/antigravity-cli/settings.json")
            let identity = try AccountIdentity(accountID: "ag@example.com", organizationID: nil, email: "ag@example.com", plan: "pro")

            try Data(#"{"theme":"dark","statusLine":true}"#.utf8).write(to: settingsFile, options: [])
            try await observation.track(identity)
            struct ObjectSettings: Decodable {
                struct Line: Decodable {
                    enum CodingKeys: String, CodingKey {
                        case command
                        case stackWithDefault = "stack_with_default"
                    }

                    let command: String
                    let stackWithDefault: Bool?
                }

                let theme: String?
                let statusLine: Line
            }
            struct FlagSettings: Decodable {
                let theme: String
                let statusLine: Bool
            }

            let installed = try JSONDecoder().decode(ObjectSettings.self, from: Data(contentsOf: settingsFile))
            expectNoDifference(installed.theme, "dark")
            let runsCaptureHelper = installed.statusLine.command.contains("relay-antigravity-capture")
            #expect(runsCaptureHelper)
            expectNoDifference(installed.statusLine.stackWithDefault, true)

            try await observation.forget(identity)
            let restored = try JSONDecoder().decode(FlagSettings.self, from: Data(contentsOf: settingsFile))
            expectNoDifference(restored.theme, "dark")
            #expect(restored.statusLine)

            try Data(#"{"statusLine":{"command":"echo custom"}}"#.utf8).write(to: settingsFile, options: [])
            try await observation.track(identity)
            let wrapped = try JSONDecoder().decode(ObjectSettings.self, from: Data(contentsOf: settingsFile))
            let hasPassThrough = wrapped.statusLine.command.contains("--pass-through")
            let preservesCustomCommand = wrapped.statusLine.command.contains("echo custom")
            #expect(hasPassThrough)
            #expect(preservesCustomCommand)

            try await observation.forget(identity)
            let restoredCommand = try JSONDecoder().decode(ObjectSettings.self, from: Data(contentsOf: settingsFile))
            expectNoDifference(restoredCommand.statusLine.command, "echo custom")

            try Data(#"{"statusLine":false}"#.utf8).write(to: settingsFile, options: [])
            let disabled = await #expect(throws: AccountError.self) {
                try await observation.track(identity)
            }
            expectNoDifference(disabled?.reason, .antigravitySettingsDisabled)

            try Data(#"{"statusLine":42}"#.utf8).write(to: settingsFile, options: [])
            let invalid = await #expect(throws: AccountError.self) {
                try await observation.track(identity)
            }
            expectNoDifference(invalid?.reason, .antigravityInvalidStatusLine)
        }
    }

    @MainActor
    @Test
    func statusItemGlyphRendersTemplateMarkAndAttentionDotOnPixelGrid() throws {
        let plain = AppDelegate.statusGlyphs.plain
        let plainRepeat = AppDelegate.statusGlyphs.plain
        let dotted = AppDelegate.statusGlyphs.attention

        #expect(plain.isTemplate)
        #expect(dotted.isTemplate)
        expectNoDifference(plain.size, CGSize(width: 22, height: 18))
        expectNoDifference(dotted.size, CGSize(width: 22, height: 18))

        let plainPixels = try PixelBuffer(image: plain)
        let repeatPixels = try PixelBuffer(image: plainRepeat)
        let dottedPixels = try PixelBuffer(image: dotted)

        expectNoDifference(plainPixels.bytes, repeatPixels.bytes)
        let dotChangedPixels = plainPixels.bytes != dottedPixels.bytes
        #expect(dotChangedPixels)

        let outerDotX = (dottedPixels.width * 19 / 22)..<(dottedPixels.width * 21 / 22)
        let dotY = (dottedPixels.height * 12 / 18)..<(dottedPixels.height * 17 / 18)
        expectNoDifference(plainPixels.alphaPixelCount(xRange: outerDotX, yRange: dotY), 0)
        let dottedAlphaCount = dottedPixels.alphaPixelCount(xRange: outerDotX, yRange: dotY) > 0
        #expect(dottedAlphaCount)
    }

    @MainActor
    @Test
    func accountCardsAlignMeterBarsBitExactlyAcrossAllGlyphStates() throws {
        let epoch = Date.testEpoch
        let store = AccountStore(environment: [:])
        let claude = try makeAccountModel(
            provider: .claude,
            email: "active@example.com",
            isActive: true,
            signIn: nil,
            windows: [
                RateLimitWindow(kind: .weekly, percent: 62, resetsAt: epoch.addingTimeInterval(3 * 86_400)),
                RateLimitWindow(kind: .model("Sonnet"), percent: 28, resetsAt: epoch.addingTimeInterval(2 * 86_400)),
            ],
            observedAt: epoch,
        )
        let codex = try makeAccountModel(
            provider: .openAI,
            email: "inactive@example.com",
            isActive: false,
            signIn: nil,
            windows: [
                RateLimitWindow(kind: .weekly, percent: 45, resetsAt: epoch.addingTimeInterval(4 * 86_400)),
                RateLimitWindow(kind: .secondaryWeekly, percent: 80, resetsAt: epoch.addingTimeInterval(10 * 86_400)),
            ],
            observedAt: epoch,
        )
        let antigravity = try makeAccountModel(
            provider: .antigravity,
            email: "signin@example.com",
            isActive: false,
            signIn: .missing,
            windows: [
                RateLimitWindow(kind: .model("Gemini weekly"), percent: 95, resetsAt: epoch.addingTimeInterval(5 * 86_400)),
                RateLimitWindow(kind: .model("Gemini 5h"), percent: 15, resetsAt: epoch.addingTimeInterval(7_200)),
                RateLimitWindow(kind: .model("Claude and GPT weekly"), percent: 70, resetsAt: epoch.addingTimeInterval(5 * 86_400)),
                RateLimitWindow(kind: .model("Claude and GPT 5h"), percent: 5, resetsAt: epoch.addingTimeInterval(3_600)),
            ],
            observedAt: epoch,
        )

        let cardsView = AccountCards(accounts: [claude, codex, antigravity], store: store, now: epoch)
            .padding(16)
            .frame(width: 384)
            .background(Color.black)

        let environment = ViewSnapshotEnvironment.deterministic
        let host = environment.hostingView(for: cardsView, layout: .sizeThatFits)
        expectNoDifference(host.bounds.width, 384)
        let hasTallCards = host.bounds.height > 200
        #expect(hasTallCards)

        let firstTree = environment.subtreeDescription(of: cardsView, layout: .fixed(width: 384, height: host.bounds.height))
        let secondTree = environment.subtreeDescription(of: cardsView, layout: .fixed(width: 384, height: host.bounds.height))
        #expect(!firstTree.isEmpty)
        expectNoDifference(firstTree, secondTree)

        let firstImage = environment.renderImage(of: cardsView, layout: .fixed(width: 384, height: host.bounds.height))
        let secondImage = environment.renderImage(of: cardsView, layout: .fixed(width: 384, height: host.bounds.height))
        let pixels = try PixelBuffer(image: firstImage)
        let repeatPixels = try PixelBuffer(image: secondImage)
        expectNoDifference(pixels.bytes, repeatPixels.bytes)

        let bars = pixels.meterTrackBands(minimumRunWidth: 400)
        expectNoDifference(bars.count, 8)

        let firstBar = try #require(bars.first)
        for bar in bars {
            expectNoDifference(bar.minX, firstBar.minX)
            expectNoDifference(bar.maxX, firstBar.maxX)
            expectNoDifference(bar.width, firstBar.width)
        }
    }

    @MainActor
    @Test
    func providerGlyphStatesShareUniformGeometryAndCapHeightMidlineAlignment() throws {
        let epoch = Date.testEpoch
        let store = AccountStore(environment: [:])
        let windows = try [
            RateLimitWindow(kind: .weekly, percent: 55, resetsAt: epoch.addingTimeInterval(3 * 86_400)),
            RateLimitWindow(kind: .secondaryWeekly, percent: 30, resetsAt: epoch.addingTimeInterval(9 * 86_400)),
        ]
        let active = try makeAccountModel(provider: .claude, email: "card@example.com", isActive: true, signIn: nil, windows: windows, observedAt: epoch)
        let inactive = try makeAccountModel(provider: .claude, email: "card@example.com", isActive: false, signIn: nil, windows: windows, observedAt: epoch)
        let signIn = try makeAccountModel(provider: .claude, email: "card@example.com", isActive: false, signIn: .missing, windows: windows, observedAt: epoch)

        let environment = ViewSnapshotEnvironment.deterministic
        func measure(_ model: AccountModel) throws -> (size: CGSize, bars: [RenderedBand], pixels: PixelBuffer) {
            let card = AccountCard(model: model, store: store, now: epoch, remove: {})
                .padding(16)
                .frame(width: 384)
                .background(Color.black)
            let host = environment.hostingView(for: card, layout: .sizeThatFits)
            let image = environment.renderImage(of: card, layout: .fixed(width: 384, height: host.bounds.height))
            let pixels = try PixelBuffer(image: image)
            return (host.bounds.size, pixels.meterTrackBands(minimumRunWidth: 400), pixels)
        }

        let activeResult = try measure(active)
        let inactiveResult = try measure(inactive)
        let signInResult = try measure(signIn)

        expectNoDifference(activeResult.size.width, 384)
        expectNoDifference(inactiveResult.size.width, 384)
        expectNoDifference(signInResult.size.width, 384)
        expectNoDifference(activeResult.size.height, inactiveResult.size.height)

        let activeFirstBar = try #require(activeResult.bars.first)
        let inactiveFirstBar = try #require(inactiveResult.bars.first)
        let signInFirstBar = try #require(signInResult.bars.first)
        expectNoDifference(activeFirstBar.minX, inactiveFirstBar.minX)
        expectNoDifference(activeFirstBar.maxX, inactiveFirstBar.maxX)
        expectNoDifference(activeFirstBar.minX, signInFirstBar.minX)
        expectNoDifference(activeFirstBar.maxX, signInFirstBar.maxX)

        let subheadlineCTFont = try #require(CTFontCreateUIFontForLanguage(.system, 11, nil))
        let capHeight = CTFontGetCapHeight(subheadlineCTFont)
        let capHeightInRange = capHeight > 5 && capHeight < 11
        #expect(capHeightInRange)

        for result in [activeResult, inactiveResult, signInResult] {
            let bar = try #require(result.bars.first)
            let glyphBounds = try #require(
                result.pixels.litVerticalBounds(
                    xRange: 32..<(bar.minX - 12),
                    yRange: (bar.minY - 44)..<bar.maxY,
                )
            )
            let labelBounds = try #require(
                result.pixels.litVerticalBounds(
                    xRange: bar.minX..<(bar.minX + 180),
                    yRange: (bar.minY - 36)..<(bar.minY - 2),
                )
            )
            let glyphMidY = Double(glyphBounds.minY + glyphBounds.maxY) * 0.5
            let labelMidY = Double(labelBounds.minY + labelBounds.maxY) * 0.5
            let alignedMidline = abs(glyphMidY - labelMidY) <= 6
            #expect(alignedMidline)
        }
    }

    @MainActor
    @Test
    func accountCardControlSizeScalesGlyphColumnMonotonicallyWhilePreservingAlignment() throws {
        let epoch = Date.testEpoch
        let store = AccountStore(environment: [:])
        let model = try makeAccountModel(
            provider: .claude,
            email: "scale@example.com",
            isActive: true,
            signIn: nil,
            windows: [
                RateLimitWindow(kind: .weekly, percent: 50, resetsAt: epoch.addingTimeInterval(3 * 86_400)),
                RateLimitWindow(kind: .model("Sonnet"), percent: 25, resetsAt: epoch.addingTimeInterval(2 * 86_400)),
            ],
            observedAt: epoch,
        )
        let environment = ViewSnapshotEnvironment.deterministic

        func measureBars(controlSize: ControlSize) throws -> [RenderedBand] {
            let card = AccountCard(model: model, store: store, now: epoch, remove: {})
                .controlSize(controlSize)
                .padding(16)
                .frame(width: 384)
                .background(Color.black)
            let host = environment.hostingView(for: card, layout: .sizeThatFits)
            let image = environment.renderImage(of: card, layout: .fixed(width: 384, height: host.bounds.height))
            return try PixelBuffer(image: image).meterTrackBands(minimumRunWidth: 400)
        }

        let smallBars = try measureBars(controlSize: .small)
        let regularBars = try measureBars(controlSize: .regular)
        let largeBars = try measureBars(controlSize: .large)

        for group in [smallBars, regularBars, largeBars] {
            expectNoDifference(group.count, 2)
            let first = try #require(group.first)
            let second = try #require(group.last)
            expectNoDifference(first.minX, second.minX)
            expectNoDifference(first.maxX, second.maxX)
        }

        let smallMinX = try #require(smallBars.first?.minX)
        let regularMinX = try #require(regularBars.first?.minX)
        let largeMinX = try #require(largeBars.first?.minX)
        let scalesMonotonically = smallMinX < regularMinX && regularMinX < largeMinX
        #expect(scalesMonotonically)
    }

    @MainActor
    @Test
    func menuBarExtraContentFitsCompactHeightWithout960ptFlash() throws {
        let environment = ViewSnapshotEnvironment.deterministic
        let loadingView = MenuBarExtraContent(store: { nil })
        let loadingHost = environment.hostingView(for: loadingView, layout: .sizeThatFits)
        expectNoDifference(loadingHost.bounds.width, 384)
        let compactHeight = loadingHost.bounds.height > 0 && loadingHost.bounds.height < 200
        #expect(compactHeight)

        let firstTree = environment.subtreeDescription(of: loadingView, layout: .fixed(width: 384, height: loadingHost.bounds.height))
        let secondTree = environment.subtreeDescription(of: loadingView, layout: .fixed(width: 384, height: loadingHost.bounds.height))
        #expect(!firstTree.isEmpty)
        expectNoDifference(firstTree, secondTree)

        let rendered = environment.renderImage(of: loadingView, layout: .fixed(width: 384, height: loadingHost.bounds.height))
        expectNoDifference(rendered.size.width, 384)
        expectNoDifference(rendered.size.height, loadingHost.bounds.height)
        let pixels = try PixelBuffer(image: rendered)
        expectNoDifference(pixels.width, 768)
        let hasHeight = pixels.height > 0
        #expect(hasHeight)
    }

    @MainActor
    private func makeAccountModel(
        provider: Provider,
        email: String,
        isActive: Bool,
        signIn: SignInCause?,
        windows: [RateLimitWindow],
        observedAt: Date,
    ) throws -> AccountModel {
        let identity = try AccountIdentity(accountID: email, organizationID: nil, email: email, plan: "pro")
        let account = Account(id: UUID(), provider: provider, identity: identity)
        let usage = AccountUsage(windows: windows, ordinaryUsageAllowed: true, observedAt: observedAt, signInExpiresAt: nil)
        let model = AccountModel(account: account, usage: signIn == nil ? .current(usage) : .stale(usage), signIn: signIn)
        model.isActive = isActive
        return model
    }
}
