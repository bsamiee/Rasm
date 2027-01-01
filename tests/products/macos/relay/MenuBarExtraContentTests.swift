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
    private let menuBar: MenuBar
    private let width: CGFloat = 384

    init() throws { menuBar = MenuBar(store: AccountStore(state: try TemporaryFolder.current.url, now: { .testEpoch })) }

    @Test func metersOfEveryCardShareTheirEdges() throws {
        let claude = try model(.claude, email: "active@example.com", isActive: true, windows: [.init(62, resetsIn: 3 * 86_400), .init(28, kind: .init(.model("Sonnet")), resetsIn: 2 * 86_400)])
        let codex = try model(.openAI, email: "inactive@example.com", windows: [.init(45, resetsIn: 4 * 86_400), .init(80, kind: .init(minutes: 20_160), resetsIn: 10 * 86_400)])
        let antigravity = try model(
            .antigravity, email: "signin@example.com", signIn: .missing,
            windows: [
                .init(95, kind: .init(.model("Gemini weekly")), resetsIn: 5 * 86_400), .init(15, kind: .init(.model("Gemini 5h")), resetsIn: 7_200),
                .init(70, kind: .init(.model("Claude and GPT weekly")), resetsIn: 5 * 86_400), .init(5, kind: .init(.model("Claude and GPT 5h")), resetsIn: 3_600)
            ])

        let cardsView = AccountCards(accounts: [claude, codex, antigravity], menuBar: menuBar, now: .testEpoch).padding(16).frame(width: width).background(Color.black)

        let offscreen = Offscreen()
        let host = offscreen.host(cardsView)
        expectNoDifference(host.bounds.width, width)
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
        let tracks = rows.split { $0.count < minimumTrackWidth }.map { band in
            band.dropFirst().reduce(band[band.startIndex]) { track, row in min(track.lowerBound, row.lowerBound)..<max(track.upperBound, row.upperBound) }
        }
        let first = try #require(tracks.first)
        expectNoDifference(tracks, Array(repeating: first, count: 7))
    }

    @Test func menuWithoutAccountsStaysCompact() throws {
        let name = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        let size = Offscreen().host(MenuBarExtraContent(menuBar: menuBar).defaultAppStorage(settings)).bounds.size
        expectNoDifference(size.width, width)
        #expect((1..<400).contains(size.height))
    }

    private func model(_ provider: Provider, email: String, isActive: Bool = false, signIn: SignInCause? = nil, windows: [RateLimitWindow]) throws -> AccountModel {
        let usage = AccountUsage(windows: IdentifiedArray(tightest: windows), observedAt: .testEpoch)
        let model = AccountModel(.init(account: try .init(email, provider: provider, plan: "pro"), usage: usage, usageIsStale: signIn != nil, signIn: signIn))
        model.isActive = isActive
        return model
    }
}
