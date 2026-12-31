internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Fixtures
internal import Foundation
internal import Observation
internal import Privacy
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) @MainActor struct SwitcherThumbnailsTests {
    private static let windows = [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2)]

    private let captures: AsyncStream<Call<SwitcherThumbnail, Result<SwitcherThumbnails.Outcome, PrivacyError>>>
    private let capture: @Sendable (SwitcherThumbnail) async throws -> Result<SwitcherThumbnails.Outcome, PrivacyError>
    private let listings = Recorded<Int>()

    init() { (captures, capture) = Call<SwitcherThumbnail, Result<SwitcherThumbnails.Outcome, PrivacyError>>.held() }

    private func request(_ window: WindowSnapshot, _ quality: SwitcherThumbnail.Quality) throws -> SwitcherThumbnail {
        let source = SwitcherThumbnail.Source(window, on: DesktopFixtures.primaryDisplay, scale: 2)
        return try #require(SwitcherThumbnail(source: source, box: CGSize(width: 80, height: 60), at: 2, quality: quality, configuration: SwitcherConfiguration()))
    }

    private func show(_ requests: [SwitcherThumbnail], in thumbnails: SwitcherThumbnails, bytes: Int = 1_024) {
        let demand = SwitcherThumbnailDemand(session: 1, sources: Set(requests.map(\.source)), requests: requests, limits: .init(tiles: 4, bytes: bytes, previewDelay: .milliseconds(80)))
        thumbnails.update(demand, missing: nil) { [capture, listings] in
            listings.append(1)
            return { request throws(PrivacyError) in try await ((try? capture(request)) ?? .success(.noFrame)).get() }
        }
    }

    private func picture(_ side: Int) throws -> Result<SwitcherThumbnails.Outcome, PrivacyError> { .success(.captured(try CGImage.drawn(width: side, height: side))) }

    private func width(_ window: WindowSnapshot, in thumbnails: SwitcherThumbnails) -> Int? { thumbnails.picture(of: SwitcherCandidate.window(window).target, .tile).outcome?[case: \.captured]?.width }

    @Test func aCaptureUnderWayIsShownThoughTheSelectionMovedOn() async throws {
        let thumbnails = SwitcherThumbnails()
        let tiles = try Self.windows.map { window in try request(window, .tile) }
        var calls = captures.makeAsyncIterator()
        show(tiles, in: thumbnails)
        let first = try #require(await calls.next(isolation: #isolation))
        show(tiles.reversed(), in: thumbnails)
        first.answer(try picture(2))
        let second = try #require(await calls.next(isolation: #isolation))
        expectNoDifference([first.input, second.input], tiles)
        expectNoDifference(width(Self.windows[0], in: thumbnails), 2)
        expectNoDifference(listings.elements.count, 1)
        thumbnails.reset(session: 1)
    }

    @Test func onlyTheWindowTheSelectionRestsOnIsPreviewed() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let thumbnails = SwitcherThumbnails(clock: HeldClock(pause: pause))
        let previews = try Self.windows.map { window in try request(window, .preview) }
        var (rests, calls) = (pauses.makeAsyncIterator(), captures.makeAsyncIterator())
        show([previews[0]], in: thumbnails)
        _ = try #require(await rests.next(isolation: #isolation))
        show([previews[1]], in: thumbnails)
        try #require(await rests.next(isolation: #isolation)).answer()
        let preview = try #require(await calls.next(isolation: #isolation))
        expectNoDifference(preview.input, previews[1])
        thumbnails.reset(session: 1)
    }

    @Test func aRenewedPictureTakesThePlaceOfTheOldOne() async throws {
        let thumbnails = SwitcherThumbnails()
        var calls = captures.makeAsyncIterator()
        let (renamed, last) = (DesktopFixtures.makeWindow(id: 1, title: "Renamed"), DesktopFixtures.makeWindow(id: 3))
        show(try Self.windows.map { window in try request(window, .tile) }, in: thumbnails)
        try #require(await calls.next(isolation: #isolation)).answer(try picture(2))
        let second = try #require(await calls.next(isolation: #isolation))
        show(try [renamed, Self.windows[1], last].map { window in try request(window, .tile) }, in: thumbnails)
        second.answer(try picture(2))
        try #require(await calls.next(isolation: #isolation)).answer(try picture(3))
        _ = try #require(await calls.next(isolation: #isolation))
        expectNoDifference(width(renamed, in: thumbnails), 3)
        thumbnails.reset(session: 1)
    }

    @Test func aPictureThatDoesNotFitIsAskedForAgainOnlyOnceItWasLetGo() async throws {
        let thumbnails = SwitcherThumbnails(clock: HeldClock())
        let windows = Self.windows + [DesktopFixtures.makeWindow(id: 3)]
        let (preview, tiles) = try (request(windows[0], .preview), windows.map { window in try request(window, .tile) })
        let (small, large) = try (picture(2), CGImage.drawn(width: 64, height: 64))
        let limit = 2 * large.bytesPerRow * large.height - 1
        var calls = captures.makeAsyncIterator()
        show([preview] + tiles, in: thumbnails, bytes: limit)
        let opening = [try #require(await calls.next(isolation: #isolation)), try #require(await calls.next(isolation: #isolation))]
        try #require(opening.first { call in call.input == preview }).answer(.success(.captured(large)))
        let target = SwitcherCandidate.window(windows[0]).target
        #expect(await Observations { thumbnails.picture(of: target, .preview).outcome?.is(\.captured) }.contains(true))
        try #require(opening.first { call in call.input == tiles[0] }).answer(.success(.captured(large)))
        let second = try #require(await calls.next(isolation: #isolation))
        second.answer(small)
        let third = try #require(await calls.next(isolation: #isolation))
        third.answer(small)
        expectNoDifference([second.input, third.input], Array(tiles.dropFirst()))
        show([preview] + tiles.dropFirst(), in: thumbnails, bytes: limit)
        show([preview] + tiles, in: thumbnails, bytes: limit)
        let again = try #require(await calls.next(isolation: #isolation))
        expectNoDifference(again.input, tiles[0])
        thumbnails.reset(session: 1)
    }

    @Test(arguments: [(.unavailable(.screenCapture), false), (.denied(.screenCapture, to: nil), true)] as [(PrivacyError, Bool)]) func aLostPermissionEndsEveryCaptureAndOnlyARefusalIsADenial(
        refusal: PrivacyError, isDenied: Bool
    ) async throws {
        let thumbnails = SwitcherThumbnails()
        var calls = captures.makeAsyncIterator()
        show(try Self.windows.map { window in try request(window, .tile) }, in: thumbnails)
        try #require(await calls.next(isolation: #isolation)).answer(try picture(2))
        try #require(await calls.next(isolation: #isolation)).answer(.failure(refusal))
        #expect(await Observations { thumbnails.missing }.contains(refusal))
        expectNoDifference(thumbnails.isDenied, isDenied)
        let outcomes = Self.windows.map { window in thumbnails.picture(of: SwitcherCandidate.window(window).target, .tile).outcome?.is(\.noPermission) }
        expectNoDifference(outcomes, [isDenied, isDenied])
        thumbnails.reset(session: 1)
    }
}
