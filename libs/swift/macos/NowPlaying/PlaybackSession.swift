private import AppKit
public import Applications
private import AsyncAlgorithms
private import Concurrency
private import Encoding
public import Foundation
private import Imaging
private import Logging
public import Observation
private import OrderedCollections
private import Privacy
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class PlaybackSession {
    private struct Selection {
        let player: Playback.Player
        let track: Playback
    }

    private nonisolated struct Cover: Equatable, Sendable {
        let identity: Playback.Identity
        let url: URL

        init?(_ track: Playback) {
            switch (track.artwork, track.artworkURL) {
            case (nil, let url?): (identity, self.url) = (track.identity, url)
            case (.some, _), (nil, nil): return nil
            }
        }

        @concurrent func load(using client: URLSession) async throws(ApplicationError) -> (cover: Self, data: Data) {
            try await ApplicationError.catching {
                let (data, response) = try await client.data(from: url)
                try ApplicationError.require((response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true, .refused)
                let image = try ImageSource.data(data).properties()
                try ApplicationError.require(image.isComplete && image.type?.conforms(to: .image) == true, .invalidData)
                return (self, data)
            }
        }
    }

    public let sources: [Playback.Source]
    private let client: URLSession
    private var permissions: OrderedDictionary<RunningApplication, Result<Permission.Status, ApplicationError>> = [:]
    private var tracks: [Selection] = []
    private var image: (cover: Cover, data: Data)?
    @ObservationIgnored private var invalidate: @MainActor @Sendable () -> Void = {}
    @ObservationIgnored private var report: @MainActor @Sendable (ApplicationError) -> Void = { _ in }

    public init(sources: [Playback.Source] = Playback.Source.allCases, client: URLSession = .shared) {
        self.sources = Array(OrderedSet(sources))
        self.client = client
    }

    private var selected: Selection? { tracks.first { $0.track.isPlaying } ?? tracks.first }

    public var current: Playback? {
        selected.map { selection in
            var track = selection.track
            track.artwork = track.artwork ?? image.flatMap { $0.cover == Cover(selection.track) ? $0.data : nil }
            return track
        }
    }

    public func current(matching identity: Playback.Identity) -> Playback? { current.flatMap { $0.identity == identity ? $0 : nil } }

    // --- [ACCESS]

    private func application(of source: Playback.Source, where isMatch: (Permission.Status) -> Bool) -> RunningApplication? {
        permissions.first { app, status in app.bundleIdentifier == source.bundleIdentifier && status.success.map(isMatch) == true }?.key
    }

    private func authorized(_ source: Playback.Source) -> RunningApplication? { application(of: source) { $0 == .granted } }

    public func requestable(_ source: Playback.Source) -> RunningApplication? { authorized(source) == nil ? application(of: source) { $0 == .notDetermined || $0 == .denied } : nil }

    public func authorize(_ source: Playback.Source) async {
        defer { invalidate() }
        do throws(ApplicationError) {
            let app = try ApplicationError.require(requestable(source), or: .notRunning)
            switch permissions[app]?.success {
            case .denied?: _ = try await Installation.open(ApplicationError.require(Permission.appleEvents.settings.url, or: .absent))
            case .some, nil: _ = try await app.automationStatus(prompting: true)
            }
        } catch .notRunning { return } catch where error.isCancellation { return } catch { report(error) }
    }

    // --- [LIFETIME]

    public func run(
        refreshingOn changes: some AsyncSequence<Void, Never> & Sendable, invalidate: @escaping @MainActor @Sendable () -> Void, onFailure: @escaping @MainActor @Sendable (ApplicationError) -> Void
    ) async {
        (self.invalidate, report) = (invalidate, onFailure)
        defer {
            (self.invalidate, report) = ({}, { _ in })
            (permissions, tracks, image) = ([:], [], nil)
        }
        let refreshes = merge(RunningApplication.listingChanges().map { _ in false }, changes.map { _ in true })
        await withDiscardingTaskGroup { group in
            sources.forEach { source in group.addTask { await self.observe(source) } }
            group.addTask { await self.loadArtwork() }
            await refreshes.forEach { isForced in await readPermissions(reusingKnown: !isForced) }
            group.cancelAll()
        }
    }

    private func readPermissions(reusingKnown: Bool) async {
        let identifiers = Set(sources.map(\.bundleIdentifier))
        do throws(ApplicationError) {
            let running = try await RunningApplication.all { app in app.bundleIdentifier.map(identifiers.contains) == true }
            let known = reusingKnown ? permissions.filter { $0.value.success != nil } : [:]
            let readings = await running.concurrentMap(
                reusing: { app in known[app].map { (app, $0) } }, { app in (app, await Result { () async throws(ApplicationError) in try await app.automationStatus() }) })
            try ApplicationError.checkCancellation()
            let failures = readings.map { app, status in permissions[app] == status || status.failure == .notRunning ? nil : status.failure }
            permissions = OrderedDictionary(readings, uniquingKeysWith: { first, _ in first })
            tracks.removeAll { entry in authorized(entry.player.source) != entry.player.application }
            try ApplicationError(failures)?.raise()
        } catch where error.isCancellation { return } catch { report(error) }
    }

    private func loadArtwork() async {
        let covers = Observations { [self] in selected.flatMap { Cover($0.track) } }.removeDuplicates().compacted()
        let loads = covers.flatMapLatest { [client] cover in CollectionOfOne(cover).async.map { cover in await Result { () async throws(ApplicationError) in try await cover.load(using: client) } } }
        await loads.forEach { loaded in
            image = loaded.success ?? image
            loaded.failure?.underlyingErrors.forEach { Logger.current.debug("Could not load playback artwork", error: $0) }
        }
    }

    private func observe(_ source: Playback.Source) async {
        let instances = Observations { [self] in authorized(source) }.removeDuplicates()
        let readings = instances.flatMapLatest { application in
            let player = application.flatMap(Playback.Player.init)
            let players = [player].compactMap(\.self).async
            return players.flatMap { player in
                let states = player.states().removeDuplicates { previous, next in previous.failure != nil && previous.failure == next.failure }
                return states.map { (player, $0) }
            }
        }
        let current = readings.prefix { _ in !Task.isCancelled }.filter { @MainActor [self] reading in authorized(source) == reading.0.application }
        await current.forEach { player, result in
            switch result {
            case .success(let track): update(player, with: track)
            case .failure(let error): settle(error, of: player).forEach(report)
            }
        }
    }

    private func update(_ player: Playback.Player, with track: Playback?) {
        let others = tracks.filter { $0.player.application != player.application }
        tracks = [track.map { Selection(player: player, track: $0) }].compactMap(\.self) + others
    }

    @discardableResult private func settle(_ error: ApplicationError, of player: Playback.Player) -> [ApplicationError] {
        switch error {
        case .notPermitted, .notRunning:
            update(player, with: nil)
            invalidate()
            return []
        case _ where error.isCancellation: return []
        default: return [error]
        }
    }

    // --- [CONTROL]

    public func control(_ action: Playback.Action, matching expected: Playback.Identity? = nil) async throws(ApplicationError) {
        let selection = try ApplicationError.require(selected, or: .absent)
        try ApplicationError.require(expected == nil || expected == selection.track.identity, .absent)
        do throws(ApplicationError) { try await ApplicationError.require(selection.player.perform(action, trackIdentifier: selection.track.trackIdentifier), .refused) } catch {
            settle(error, of: selection.player)
            throw error
        }
    }
}
