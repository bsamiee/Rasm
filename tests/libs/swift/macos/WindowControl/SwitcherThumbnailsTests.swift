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

    private func listing(
        capturing capture: @escaping @Sendable (SwitcherThumbnail) async throws -> SwitcherThumbnails.Outcome, onList: @escaping @Sendable () -> Void = {}
    ) -> @Sendable () async -> @Sendable (SwitcherThumbnail) async -> SwitcherThumbnails.Outcome {
        {
            onList()
            return { request in (try? await capture(request)) ?? .noFrame }
        }
    }

    private func width(of window: WindowSnapshot, in thumbnails: SwitcherThumbnails) -> Int? {
        switch thumbnails.picture(of: SwitcherCandidate.window(window).target, .tile).outcome {
        case .captured(let image)?: image.width
        case .noFrame?, .noPermission?, nil: nil
        }
    }

    @Test(.timeLimit(.minutes(1))) func aCaptureUnderWayIsShownThoughTheSelectionMovedOn() async throws {
        let (captures, capture) = Call<SwitcherThumbnail, SwitcherThumbnails.Outcome>.held()
        let thumbnails = SwitcherThumbnails()
        let tiles = try Self.windows.map { window in try request(window, .tile) }
        var calls = captures.makeAsyncIterator()

        thumbnails.update(demand(tiles), isAllowed: true, listing: listing(capturing: capture))
        let first = try #require(await calls.next(isolation: #isolation))
        thumbnails.update(demand(tiles.reversed()), isAllowed: true, listing: listing(capturing: capture))
        first.answer(.captured(try CGImage.drawn(width: 2, height: 2)))
        _ = try #require(await calls.next(isolation: #isolation))

        expectNoDifference(width(of: Self.windows[0], in: thumbnails), 2)
        thumbnails.reset(session: 1)
    }

    @Test(.timeLimit(.minutes(1))) func onlyTheWindowTheSelectionRestsOnIsPreviewed() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (captures, capture) = Call<SwitcherThumbnail, SwitcherThumbnails.Outcome>.held()
        let thumbnails = SwitcherThumbnails(clock: HeldClock(pause: pause))
        let previews = try Self.windows.map { window in try request(window, .preview) }
        var (rests, calls) = (pauses.makeAsyncIterator(), captures.makeAsyncIterator())

        thumbnails.update(demand([previews[0]]), isAllowed: true, listing: listing(capturing: capture))
        _ = try #require(await rests.next(isolation: #isolation))
        thumbnails.update(demand([previews[1]]), isAllowed: true, listing: listing(capturing: capture))
        try #require(await rests.next(isolation: #isolation)).answer()

        let preview = try #require(await calls.next(isolation: #isolation))
        expectNoDifference(preview.input, previews[1])
        thumbnails.reset(session: 1)
    }

    @Test(.timeLimit(.minutes(1))) func theWindowsAreListedOnceForAllTheirPictures() async throws {
        let (captures, capture) = Call<SwitcherThumbnail, SwitcherThumbnails.Outcome>.held()
        let thumbnails = SwitcherThumbnails()
        let listings = Atomic(0)
        var calls = captures.makeAsyncIterator()

        let list = listing(capturing: capture) { listings.wrappingAdd(1, ordering: .relaxed) }
        thumbnails.update(demand(try Self.windows.map { window in try request(window, .tile) }), isAllowed: true, listing: list)
        try #require(await calls.next(isolation: #isolation)).answer(.captured(try CGImage.drawn(width: 2, height: 2)))
        _ = try #require(await calls.next(isolation: #isolation))

        expectNoDifference(listings.load(ordering: .relaxed), 1)
        thumbnails.reset(session: 1)
    }

    @Test(.timeLimit(.minutes(1))) func aRenewedPictureTakesThePlaceOfTheOldOne() async throws {
        let (captures, capture) = Call<SwitcherThumbnail, SwitcherThumbnails.Outcome>.held()
        let thumbnails = SwitcherThumbnails()
        var calls = captures.makeAsyncIterator()
        let (renamed, last) = (DesktopFixtures.makeWindow(id: 1, title: "Renamed"), DesktopFixtures.makeWindow(id: 3))
        let (old, new) = try (CGImage.drawn(width: 2, height: 2), CGImage.drawn(width: 3, height: 3))

        thumbnails.update(demand(try Self.windows.map { window in try request(window, .tile) }), isAllowed: true, listing: listing(capturing: capture))
        try #require(await calls.next(isolation: #isolation)).answer(.captured(old))
        let second = try #require(await calls.next(isolation: #isolation))
        thumbnails.update(demand(try [renamed, Self.windows[1], last].map { window in try request(window, .tile) }), isAllowed: true, listing: listing(capturing: capture))
        second.answer(.captured(old))
        try #require(await calls.next(isolation: #isolation)).answer(.captured(new))
        _ = try #require(await calls.next(isolation: #isolation))

        expectNoDifference(width(of: renamed, in: thumbnails), 3)
        thumbnails.reset(session: 1)
    }
}
