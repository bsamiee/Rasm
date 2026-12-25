internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Fixtures
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct SwitcherThumbnailsTests {
    private static let windows = [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2)]

    private func request(_ window: WindowSnapshot, _ quality: SwitcherThumbnail.Quality) throws -> SwitcherThumbnail {
        let source = SwitcherThumbnail.Source(window, scale: 2)
        return try #require(SwitcherThumbnail(source: source, isVisible: true, box: CGSize(width: 80, height: 60), at: 2, quality: quality, configuration: SwitcherConfiguration()))
    }

    private func demand(_ requests: [SwitcherThumbnail]) -> SwitcherThumbnailDemand {
        SwitcherThumbnailDemand(session: 1, sources: Set(requests.map(\.source)), requests: requests, limits: .init(tiles: 4, bytes: 1_024, previewDelay: .milliseconds(80)))
    }

    private func demand(previewing window: WindowSnapshot) throws -> SwitcherThumbnailDemand {
        let tiles = [window] + Self.windows.filter { other in other.id != window.id }
        return try demand([request(window, .preview)] + tiles.map { tile in try request(tile, .tile) })
    }

    @Test(.timeLimit(.minutes(1))) func aStepKeepsTheTilesBeingCapturedAndPreviewsTheWindowItRestsOn() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (captures, capture) = Call<SwitcherThumbnail, SwitcherThumbnails.Outcome>.held()
        let listings = Mutex(0)
        let thumbnails = SwitcherThumbnails(clock: HeldClock(pause: pause))
        let list: @Sendable () async -> @Sendable (SwitcherThumbnail) async -> SwitcherThumbnails.Outcome = {
            listings.withLock { count in count += 1 }
            return { request in (try? await capture(request)) ?? .noFrame }
        }
        var (rests, calls) = (pauses.makeAsyncIterator(), captures.makeAsyncIterator())

        thumbnails.update(try demand(previewing: Self.windows[0]), isAllowed: true, listing: list)
        let kept = try #require(await calls.next(isolation: #isolation))
        _ = await rests.next(isolation: #isolation)
        thumbnails.update(try demand(previewing: Self.windows[1]), isAllowed: true, listing: list)
        let rest = try #require(await rests.next(isolation: #isolation))
        kept.answer(.noFrame)
        let other = try #require(await calls.next(isolation: #isolation))
        rest.answer()
        let preview = try #require(await calls.next(isolation: #isolation))

        let targets = Self.windows.map { window in SwitcherCandidate.window(window).target }
        let expected: [SwitcherThumbnail.Slot] = [.init(target: targets[0], quality: .tile), .init(target: targets[1], quality: .tile), .init(target: targets[1], quality: .preview)]
        expectNoDifference([kept, other, preview].map(\.input.slot), expected)
        expectNoDifference(listings.withLock(\.self), 1)
        thumbnails.reset(session: 1)
    }

    @Test(.timeLimit(.minutes(1))) func aRenewedPictureTakesThePlaceOfTheOldOne() async throws {
        let (captures, capture) = Call<SwitcherThumbnail, SwitcherThumbnails.Outcome>.held()
        let thumbnails = SwitcherThumbnails()
        let list: @Sendable () async -> @Sendable (SwitcherThumbnail) async -> SwitcherThumbnails.Outcome = { { request in (try? await capture(request)) ?? .noFrame } }
        var calls = captures.makeAsyncIterator()
        let (renamed, last) = (DesktopFixtures.makeWindow(id: 1, title: "Renamed"), DesktopFixtures.makeWindow(id: 3))
        let (old, new) = try (CGImage.drawn(width: 2, height: 2), CGImage.drawn(width: 3, height: 3))

        thumbnails.update(demand(try Self.windows.map { window in try request(window, .tile) }), isAllowed: true, listing: list)
        try #require(await calls.next(isolation: #isolation)).answer(.captured(old))
        let second = try #require(await calls.next(isolation: #isolation))
        thumbnails.update(demand(try [renamed, Self.windows[1], last].map { window in try request(window, .tile) }), isAllowed: true, listing: list)
        second.answer(.captured(old))
        try #require(await calls.next(isolation: #isolation)).answer(.captured(new))
        _ = try #require(await calls.next(isolation: #isolation))

        let shown: Int? =
            switch thumbnails.picture(of: SwitcherCandidate.window(renamed).target, .tile).outcome {
            case .captured(let image)?: image.width
            case .noFrame?, .noPermission?, nil: nil
            }
        expectNoDifference(shown, 3)
        thumbnails.reset(session: 1)
    }
}
