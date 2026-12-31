internal import CasePathsCore
internal import Concurrency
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
    private nonisolated static let access: [(reason: PrivacyError, denied: Bool)] = [
        (.unavailable(.screenCapture), false), (.notDetermined(.screenCapture, to: nil), false), (.denied(.screenCapture, to: nil), true), (.restricted(.screenCapture), true)
    ]

    private let captures = Call<SwitcherThumbnail, Result<SwitcherThumbnails.Outcome, PrivacyError>>.held()
    private let listings = Recorded<Int>()
    private let thumbnails = SwitcherThumbnails(clock: HeldClock())
    private let tiles: [SwitcherThumbnail]

    init() throws { tiles = try Self.windows.map { try Self.request($0, .tile) } }

    private static func request(_ window: WindowSnapshot, _ quality: SwitcherThumbnail.Quality) throws -> SwitcherThumbnail {
        let source = SwitcherThumbnail.Source(window, on: DesktopFixtures.primaryDisplay, scale: 2)
        return try #require(SwitcherThumbnail(source: source, box: CGSize(width: 80, height: 60), at: 2, quality: quality, configuration: SwitcherConfiguration()))
    }

    private func demand(_ requests: [SwitcherThumbnail], session: UInt64 = 1, bytes: Int = 1_024) -> SwitcherThumbnailDemand {
        SwitcherThumbnailDemand(session: session, sources: Set(requests.map(\.source)), requests: requests, limits: .init(tiles: 3, bytes: bytes, previewDelay: .milliseconds(80)))
    }

    private var listing: @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> SwitcherThumbnails.Outcome {
        { [capture = captures.dependency, listings] in
            listings.append(1)
            return { request throws(PrivacyError) in
                switch await Result(catching: { try await capture(request) }) {
                case .success(let reply): return try reply.get()
                case .failure(let error):
                    #expect(error is CancellationError)
                    return .noFrame
                }
            }
        }
    }

    private func show(_ requests: [SwitcherThumbnail], session: UInt64 = 1, bytes: Int = 1_024) { thumbnails.update(demand(requests, session: session, bytes: bytes), missing: nil, listing: listing) }

    private func next(
        _ expected: SwitcherThumbnail, sourceLocation: SourceLocation = #Testing::sourceLocation
    ) async throws -> Call<SwitcherThumbnail, Result<SwitcherThumbnails.Outcome, PrivacyError>> {
        var calls = captures.calls.makeAsyncIterator()
        let call = try #require(await calls.next(isolation: #isolation), sourceLocation: sourceLocation)
        #expect(call.input == expected, sourceLocation: sourceLocation)
        return call
    }

    private func pin(
        _ image: CGImage, for preview: SwitcherThumbnail, alongside tiles: [SwitcherThumbnail], bytes: Int
    ) async throws -> Call<SwitcherThumbnail, Result<SwitcherThumbnails.Outcome, PrivacyError>> {
        var calls = captures.calls.makeAsyncIterator()
        show([preview] + tiles, bytes: bytes)
        let opening = [try #require(await calls.next(isolation: #isolation)), try #require(await calls.next(isolation: #isolation))]
        try #require(opening.first { $0.input == preview }).answer(.success(.captured(image)))
        let picture = thumbnails.picture(of: preview.source.target, .preview)
        #expect(await Observations { picture.outcome?[case: \.captured]?.height }.contains(image.height))
        return try #require(opening.first { $0.input == tiles.first })
    }

    // --- [ACCESS]

    @Test(arguments: [true, false]) func anUnansweredRequestIsMadeAtMostOncePerShowing(requesting: Bool) async throws {
        defer { thumbnails.reset(session: 2) }
        let (observed, asked) = (Recorded<UInt64>(), Recorded<UInt64>())
        func follow(_ next: SwitcherThumbnailDemand) async {
            await thumbnails.follow(
                next, requesting: requesting,
                observe: { receive in
                    observed.append(next.session)
                    await receive(.notDetermined(.screenCapture, to: nil))
                },
                request: {
                    asked.append(next.session)
                    return .unavailable(.screenCapture)
                }, listing: listing)
        }
        await follow(demand(tiles))
        let initial: PrivacyError = requesting ? .unavailable(.screenCapture) : .notDetermined(.screenCapture, to: nil)
        expectNoDifference(thumbnails.missing, initial)
        await follow(demand([]))
        #expect(thumbnails.missing == nil)
        await follow(demand(tiles.reversed()))
        expectNoDifference(thumbnails.missing, .notDetermined(.screenCapture, to: nil))
        await follow(demand(tiles, session: 2))
        expectNoDifference(thumbnails.missing, initial)
        expectNoDifference(observed.elements, [1, 1, 2])
        expectNoDifference(asked.elements, requesting ? [1, 2] : [])
        expectNoDifference(listings.elements, [])
    }

    @Test(arguments: [true, false]) func aCancelledOrSupersededRequestCannotPublishADenial(cancel: Bool) async throws {
        let tile = tiles[0]
        let wanted = demand([tile])
        let (asked, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let earlier = Task {
            await thumbnails.follow(
                wanted, requesting: true, observe: { receive in await receive(.notDetermined(.screenCapture, to: nil)) },
                request: {
                    asked.resolve()
                    _ = await release.wait()
                    return .denied(.screenCapture, to: nil)
                }, listing: listing)
        }
        defer {
            release.resolve()
            await earlier.value
            thumbnails.reset(session: wanted.session)
        }
        try await asked.value()
        let cancelled = cancel ? earlier : nil
        cancelled?.cancel()
        (cancel ? release : nil)?.resolve()
        await cancelled?.value
        #expect(thumbnails.missing == nil)
        await thumbnails.follow(
            wanted, requesting: true,
            observe: { receive in
                await receive(.notDetermined(.screenCapture, to: nil))
                await receive(nil)
            },
            request: {
                Issue.record("A second request started while the first was pending")
                return .unavailable(.screenCapture)
            }, listing: listing)
        let picture = thumbnails.picture(of: tile.source.target, .tile)
        try await next(tile).answer(try self.picture(3))
        #expect(await Observations { picture.outcome?[case: \.captured]?.width }.contains(3))
        release.resolve()
        await earlier.value
        #expect(thumbnails.missing == nil)
        expectNoDifference(picture.outcome?[case: \.captured]?.width, 3)
        expectNoDifference(listings.elements.count, 1)
    }

    // --- [CAPTURES]

    @Test func aNewSessionRevokesTheOldCaptureAndAnEmptyDemandClearsItsImage() async throws {
        defer { thumbnails.reset(session: 2) }
        let tile = tiles[0]
        show([tile])
        let old = try await next(tile)
        show([tile], session: 2)
        let current = try await next(tile)
        let picture = thumbnails.picture(of: tile.source.target, .tile)
        thumbnails.reset(session: 1)
        old.answer(try self.picture(2))
        current.answer(try self.picture(3))
        #expect(await Observations { picture.outcome?[case: \.captured]?.width }.contains(3))
        show([], session: 2)
        #expect(picture.outcome == nil)
        expectNoDifference(listings.elements.count, 2)
    }

    private func picture(_ side: Int) throws -> Result<SwitcherThumbnails.Outcome, PrivacyError> { .success(.captured(try CGImage.drawn(width: side, height: side))) }
    private func width(_ tile: SwitcherThumbnail) -> Int? { thumbnails.picture(of: tile.source.target, .tile).outcome?[case: \.captured]?.width }

    @Test func aCaptureUnderWayIsShownThoughTheSelectionMovedOn() async throws {
        defer { thumbnails.reset(session: 1) }
        show(tiles)
        let first = try await next(tiles[0])
        show(tiles.reversed())
        first.answer(try picture(2))
        _ = try await next(tiles[1])
        expectNoDifference(width(tiles[0]), 2)
        expectNoDifference(listings.elements.count, 1)
    }

    @Test func onlyTheWindowTheSelectionRestsOnIsPreviewed() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let thumbnails = SwitcherThumbnails(clock: HeldClock(pause: pause))
        defer { thumbnails.reset(session: 1) }
        let previews = try Self.windows.map { window in try Self.request(window, .preview) }
        var rests = pauses.makeAsyncIterator()
        func select(_ preview: SwitcherThumbnail) async throws -> Call<Duration, Void> {
            let wanted = demand([preview])
            thumbnails.update(wanted, missing: nil, listing: listing)
            let rest = try #require(await rests.next(isolation: #isolation))
            expectNoDifference(rest.input, wanted.limits.previewDelay)
            return rest
        }
        let first = try await select(previews[0])
        try await select(previews[1]).answer()
        first.answer()
        _ = try await next(previews[1])
    }

    @Test func aRenewedPictureTakesThePlaceOfTheOldOne() async throws {
        defer { thumbnails.reset(session: 1) }
        let renamed = try Self.request(DesktopFixtures.makeWindow(id: 1, title: "Renamed"), .tile)
        let last = try Self.request(DesktopFixtures.makeWindow(id: 3), .tile)
        show(tiles)
        try await next(tiles[0]).answer(try picture(2))
        let second = try await next(tiles[1])
        expectNoDifference(width(tiles[0]), 2)
        show([renamed, tiles[1], last])
        #expect(width(renamed) == nil)
        second.answer(try picture(2))
        try await next(renamed).answer(try picture(3))
        _ = try await next(last)
        expectNoDifference(width(renamed), 3)
        expectNoDifference(listings.elements.count, 2)
    }

    @Test(arguments: [(64, nil), (128, 32), (nil, 32)] as [(Int?, Int?)]) func resizingATileWhileItsPreviewIsPinned(replacement: Int?, remaining: Int?) async throws {
        defer { thumbnails.reset(session: 1) }
        let square = CGRect(x: 0, y: 0, width: 256, height: 256)
        let narrow = CGRect(x: 0, y: 0, width: 256, height: 16)
        let window = DesktopFixtures.makeWindow(id: 1, frame: square)
        func fitted(_ window: WindowSnapshot, height: Int, quality: SwitcherThumbnail.Quality = .tile) throws -> SwitcherThumbnail {
            let source = SwitcherThumbnail.Source(window, on: DesktopFixtures.primaryDisplay, scale: 1)
            return try #require(SwitcherThumbnail(source: source, box: CGSize(width: 256, height: CGFloat(height)), at: 1, quality: quality, configuration: SwitcherConfiguration()))
        }
        let preview = try fitted(window, height: 64, quality: .preview)
        let (small, medium, larger) = try (fitted(window, height: 16), fitted(window, height: 32), fitted(window, height: replacement ?? 64))
        let second = try fitted(DesktopFixtures.makeWindow(id: 2, frame: narrow), height: 16)
        let third = try fitted(DesktopFixtures.makeWindow(id: 3, frame: narrow), height: 16)
        let (pinned, tile) = try (CGImage.drawn(width: 64, height: 64), CGImage.drawn(width: 32, height: 32))
        let bytes = pinned.bytesPerRow * pinned.height + tile.bytesPerRow * tile.height
        let original = thumbnails.picture(of: preview.source.target, .preview)
        let resized = thumbnails.picture(of: preview.source.target, .tile)
        try await pin(pinned, for: preview, alongside: [small], bytes: bytes).answer(try picture(16))
        #expect(await Observations { resized.outcome?[case: \.captured]?.height }.contains(16))
        show([preview, medium], bytes: bytes)
        try await next(medium).answer(.success(.captured(tile)))
        #expect(await Observations { resized.outcome?[case: \.captured]?.height }.contains(32))
        show([preview, larger, second], bytes: bytes)
        try await next(larger).answer(try replacement.map(picture) ?? .success(.noFrame))
        let waiting = try await next(second)
        expectNoDifference(original.outcome?[case: \.captured]?.height, 64)
        expectNoDifference(resized.outcome?[case: \.captured]?.height, remaining)
        show([preview, medium, second, third], bytes: bytes)
        waiting.answer(.success(.noFrame))
        switch remaining {
        case nil: try await next(medium).answer(.success(.captured(tile)))
        case .some: ()
        }
        _ = try await next(third)
        expectNoDifference(resized.outcome?[case: \.captured]?.height, 32)
    }

    @Test func aStaleTileRevokesItsPreviewAndLeavesOtherWindowsQueued() async throws {
        defer { thumbnails.reset(session: 1) }
        let preview = try Self.request(Self.windows[0], .preview)
        let pinned = try CGImage.drawn(width: 16, height: 16)
        let picture = thumbnails.picture(of: preview.source.target, .preview)
        try await pin(pinned, for: preview, alongside: tiles, bytes: pinned.bytesPerRow * pinned.height).answer(.success(.stale))
        _ = try await next(tiles[1])
        #expect(picture.outcome == nil)
        #expect(thumbnails.picture(of: preview.source.target, .tile).outcome == nil)
        expectNoDifference(listings.elements.count, 1)
    }

    @Test func aPictureThatDoesNotFitIsAskedForAgainOnlyOnceItWasLetGo() async throws {
        defer { thumbnails.reset(session: 1) }
        let preview = try Self.request(Self.windows[0], .preview)
        let all = try tiles + [Self.request(DesktopFixtures.makeWindow(id: 3), .tile)]
        let (small, large) = try (picture(2), CGImage.drawn(width: 64, height: 64))
        let limit = 2 * large.bytesPerRow * large.height - 1
        try await pin(large, for: preview, alongside: all, bytes: limit).answer(.success(.captured(large)))
        try await next(all[1]).answer(small)
        try await next(all[2]).answer(small)
        show([preview] + all.dropFirst(), bytes: limit)
        show([preview] + all, bytes: limit)
        _ = try await next(all[0])
    }

    @Test(arguments: Self.access, [false, true]) func aLostPermissionEndsEveryCaptureAndOnlyARefusalIsADenial(access: (reason: PrivacyError, denied: Bool), fromCapture: Bool) async throws {
        defer { thumbnails.reset(session: 1) }
        show(tiles)
        try await next(tiles[0]).answer(try picture(2))
        let second = try await next(tiles[1])
        expectNoDifference(width(tiles[0]), 2)
        fromCapture ? second.answer(.failure(access.reason)) : thumbnails.update(demand(tiles), missing: access.reason, listing: listing)
        #expect(await Observations { thumbnails.missing }.contains(access.reason))
        expectNoDifference(thumbnails.isDenied, access.denied)
        let outcomes = tiles.map { tile in thumbnails.picture(of: tile.source.target, .tile).outcome }
        expectNoDifference(outcomes.map { $0?.is(\.noPermission) }, [access.denied, access.denied])
        expectNoDifference(outcomes.map { $0?.is(\.noFrame) }, [!access.denied, !access.denied])
        expectNoDifference(listings.elements.count, 1)
    }
}
