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

@testable internal import Relay

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder) struct MenuBarExtraContentTests {
    private func model(provider: Provider, email: String, isActive: Bool, signIn: SignInCause?, windows: [RateLimitWindow], observedAt: Date) throws -> AccountModel {
        let usage = AccountUsage(windows: IdentifiedArray(tightest: windows), observedAt: observedAt)
        let model = AccountModel(.init(account: try .named(email, with: provider, plan: "pro"), usage: usage, usageIsStale: signIn != nil, signIn: signIn))
        model.isActive = isActive
        return model
    }

    @Test func metersOfEveryCardShareTheirEdges() throws {
        let epoch = Date.testEpoch
        let menuBar = MenuBar(store: AccountStore(state: try TemporaryFolder.current.url, now: { epoch }))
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

        let image = try offscreen.raster(of: host)
        let rows = (0..<image.height).map { y -> Range<Int> in
            let runs = (0..<image.width).split { x in
                let pixel = image[x, y]
                return max(pixel.x, pixel.y, pixel.z) <= 2
            }
            return runs.max { first, second in first.count < second.count } ?? (0..<0)
        }
        let minimumTrackWidth = Int((200 * offscreen.scale).rounded(.up))
        let tracks = rows.split { $0.count < minimumTrackWidth }.compactMap { band -> Range<Int>? in
            switch (band.lazy.map(\.lowerBound).min(), band.lazy.map(\.upperBound).max()) {
            case (let left?, let right?): left..<right
            default: nil
            }
        }
        let first = try #require(tracks.first)
        expectNoDifference(tracks, Array(repeating: first, count: 7))
    }

    @Test func menuWithoutAccountsStaysCompact() throws {
        let menuBar = MenuBar(store: AccountStore(state: try TemporaryFolder.current.url, now: { .testEpoch }))
        let name = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        let size = Offscreen().host(MenuBarExtraContent(menuBar: menuBar).defaultAppStorage(settings)).bounds.size
        expectNoDifference(size.width, 384)
        #expect((1..<400).contains(size.height))
    }
}
