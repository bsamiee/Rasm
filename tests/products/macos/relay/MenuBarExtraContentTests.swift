internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable import Relay

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Raster<SIMD4<UInt8>> {
    private func isLit(x: Int, y: Int, threshold: UInt8 = 2) -> Bool {
        let pixel = self[x, y]
        return max(pixel.x, pixel.y, pixel.z) > threshold
    }

    fileprivate func meterTrackBands(minimumRunWidth: Int, threshold: UInt8 = 2) -> [RenderedBand] {
        let matchingRows: [(y: Int, minX: Int, maxX: Int)] = (0..<height).compactMap { row in
            longestLitRun(inRow: row, threshold: threshold).flatMap { run in run.maxX - run.minX + 1 >= minimumRunWidth ? (row, run.minX, run.maxX) : nil }
        }
        let runs = Dictionary(grouping: matchingRows.enumerated()) { row in row.element.y - row.offset }
        return runs.sorted { earlier, later in earlier.key < later.key }.compactMap { _, run in
            let rows = run.lazy.map(\.element)
            return switch (rows.map(\.minX).min(), rows.map(\.maxX).max(), rows.first?.y, rows.last?.y) {
            case (let minX?, let maxX?, let minY?, let maxY?): RenderedBand(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
            default: nil
            }
        }
    }

    private func longestLitRun(inRow row: Int, threshold: UInt8) -> (minX: Int, maxX: Int)? {
        (0..<width).split { column in !isLit(x: column, y: row, threshold: threshold) }.max { lhs, rhs in lhs.count < rhs.count }.flatMap { run in
            run.first.flatMap { first in run.last.map { last in (first, last) } }
        }
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct RenderedBand: Equatable, Sendable {
    let minX: Int
    let maxX: Int
    let minY: Int
    let maxY: Int

    var width: Int { maxX - minX + 1 }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder) struct MenuBarExtraContentTests {
    private func model(provider: Provider, email: String, isActive: Bool, signIn: SignInCause?, windows: [RateLimitWindow], observedAt: Date) throws -> AccountModel {
        let identity = try AccountIdentity(accountID: email, organizationID: nil, email: email, plan: "pro")
        let account = Account(id: UUID(), provider: provider, identity: identity)
        let usage = AccountUsage(windows: IdentifiedArray(tightest: windows), observedAt: observedAt)
        let model = AccountModel(account, usage: usage, isStale: signIn != nil, signIn: signIn)
        model.isActive = isActive
        return model
    }

    @Test func metersOfEveryCardShareTheirEdges() throws {
        let epoch = Date.testEpoch
        let menuBar = MenuBar(store: AccountStore(state: try TemporaryFolder.current.url))
        let claude = try model(
            provider: .claude, email: "active@example.com", isActive: true, signIn: nil,
            windows: [
                RateLimitWindow(kind: .weekly, percent: 62, resetsAt: epoch.addingTimeInterval(3 * 86_400), observedAt: epoch),
                RateLimitWindow(kind: RateLimitKind(.model("Sonnet")), percent: 28, resetsAt: epoch.addingTimeInterval(2 * 86_400), observedAt: epoch)
            ], observedAt: epoch)
        let codex = try model(
            provider: .openAI, email: "inactive@example.com", isActive: false, signIn: nil,
            windows: [
                RateLimitWindow(kind: .weekly, percent: 45, resetsAt: epoch.addingTimeInterval(4 * 86_400), observedAt: epoch),
                RateLimitWindow(kind: RateLimitKind(minutes: 20_160), percent: 80, resetsAt: epoch.addingTimeInterval(10 * 86_400), observedAt: epoch)
            ], observedAt: epoch)
        let antigravity = try model(
            provider: .antigravity, email: "signin@example.com", isActive: false, signIn: .missing,
            windows: [
                RateLimitWindow(kind: RateLimitKind(.model("Gemini weekly")), percent: 95, resetsAt: epoch.addingTimeInterval(5 * 86_400), observedAt: epoch),
                RateLimitWindow(kind: RateLimitKind(.model("Gemini 5h")), percent: 15, resetsAt: epoch.addingTimeInterval(7_200), observedAt: epoch),
                RateLimitWindow(kind: RateLimitKind(.model("Claude and GPT weekly")), percent: 70, resetsAt: epoch.addingTimeInterval(5 * 86_400), observedAt: epoch),
                RateLimitWindow(kind: RateLimitKind(.model("Claude and GPT 5h")), percent: 5, resetsAt: epoch.addingTimeInterval(3_600), observedAt: epoch)
            ], observedAt: epoch)

        let cardsView = AccountCards(accounts: [claude, codex, antigravity], menuBar: menuBar, now: epoch).padding(16).frame(width: 384).background(Color.black)

        let offscreen = Offscreen()
        let host = offscreen.host(cardsView)
        expectNoDifference(host.bounds.width, 384)
        #expect(host.bounds.height > 200)

        let bars = try offscreen.raster(of: host).meterTrackBands(minimumRunWidth: 400)
        expectNoDifference(bars.count, 7)

        let firstBar = try #require(bars.first)
        bars.forEach { bar in
            expectNoDifference(bar.minX, firstBar.minX)
            expectNoDifference(bar.maxX, firstBar.maxX)
            expectNoDifference(bar.width, firstBar.width)
        }
    }

    @Test func menuWithoutAccountsStaysCompact() throws {
        let menuBar = MenuBar(store: AccountStore(state: try TemporaryFolder.current.url))
        let size = Offscreen().host(MenuBarExtraContent(menuBar: menuBar)).bounds.size
        expectNoDifference(size.width, 384)
        #expect((1..<400).contains(size.height))
    }
}
