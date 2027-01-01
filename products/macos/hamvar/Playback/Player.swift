private import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
private import Encoding
internal import Foundation
private import Imaging
private import Logging
private import NIOHTTP1
internal import NowPlaying
internal import Observation
private import OrderedCollections
internal import Privacy
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Player {
    private nonisolated struct Cover: Equatable, Sendable {
        let identity: Playback.Identity
        let url: URL

        init?(_ track: Playback) {
            switch (track.artwork, track.artworkURL) {
            case (nil, let url?): (identity, self.url) = (track.identity, url)
            default: return nil
            }
        }

        @concurrent func load() async -> (cover: Self, data: Data)? {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                let status = (response as? HTTPURLResponse).map { HTTPResponseStatus(statusCode: $0.statusCode) }
                switch status {
                case .ok:
                    let image = try ImageSource.data(data).properties()
                    return image.isComplete && image.type?.conforms(to: .image) == true ? (self, data) : nil
                default: return nil
                }
            } catch where Task.isCancelled { return nil } catch {
                Logger.current.debug("Could not load playback artwork", error: error)
                return nil
            }
        }
    }

    let sources = Playback.Source.allCases.map(\.bundleIdentifier)
    private var permissions: OrderedDictionary<RunningApplication, Result<Permission.Status, ApplicationError>> = [:]
    private var tracks: [(player: Playback.Player, track: Playback)] = []
    private var artwork: (cover: Cover, data: Data)?
    @ObservationIgnored private weak var session: Session?

    private var selected: (player: Playback.Player, track: Playback)? { tracks.first { $0.track.isPlaying } ?? tracks.first }
    var current: Playback? {
        selected.map { _, track in
            var result = track
            switch artwork {
            case let image? where image.cover == Cover(track): result.artwork = image.data
            default: break
            }
            return result
        }
    }

    private func authorized(_ identifier: String) -> RunningApplication? { permissions.first { $0.key.bundleIdentifier == identifier && $0.value == .success(.granted) }?.key }

    private func requestable(_ identifier: String) -> RunningApplication? {
        authorized(identifier) == nil
            ? permissions.first { application, status in application.bundleIdentifier == identifier && (status == .success(.notDetermined) || status == .success(.denied)) }?.key : nil
    }

    func requiresApproval(_ bundleIdentifier: String) -> Bool { requestable(bundleIdentifier) != nil }

    func run(in session: Session) async {
        self.session = session
        defer {
            self.session = nil
            permissions.removeAll()
            tracks.removeAll()
            artwork = nil
        }
        let refreshes = merge(RunningApplication.listingChanges().map { false }, session.access.refreshes.map { true })
        await withDiscardingTaskGroup { group in
            sources.forEach { identifier in group.addTask { await self.observe(identifier) } }
            group.addTask { await self.loadArtwork() }
            await refreshes.forEach { refresh in
                do throws(ApplicationError) {
                    let running = try await RunningApplication.all { [sources] app in app.bundleIdentifier.map(sources.contains) == true }
                    let readings = await running.concurrentMap(reusing: { [permissions] app in
                        switch permissions[app] {
                        case .success(let status) where !refresh: (app, Result<Permission.Status, ApplicationError>.success(status))
                        default: nil
                        }
                    }) { app in (app, await Result { () async throws(ApplicationError) in try await app.automationStatus() }) }
                    try ApplicationError.checkCancellation()
                    let errors = readings.map { app, status -> ApplicationError? in
                        switch status {
                        case .failure(.notRunning), .failure(.cancelled), .success: nil
                        case .failure(let cause): permissions[app] == status ? nil : cause
                        }
                    }
                    let latest = OrderedDictionary(readings, uniquingKeysWith: { first, _ in first })
                    switch latest {
                    case permissions: break
                    default:
                        permissions = latest
                        tracks.removeAll { entry in authorized(entry.track.application) != entry.player.application }
                    }
                    switch ApplicationError(errors) {
                    case let error?: session.report(error)
                    case nil: break
                    }
                } catch .cancelled { return } catch { session.report(error) }
            }
            group.cancelAll()
        }
    }

    private func loadArtwork() async {
        let changes = Observations { [self] in selected.flatMap { Cover($0.track) } }.removeDuplicates()
        await changes.flatMapLatest { source in CollectionOfOne(source).async.map { await $0?.load() } }.forEach { image in artwork = image }
    }

    private func observe(_ identifier: String) async {
        let instances = Observations { [self] in authorized(identifier) }.removeDuplicates()
        let readings = instances.flatMapLatest { application in
            CollectionOfOne(application.flatMap(Playback.Player.init)).async.compactMap(\.self).flatMap { player in
                player.states().removeDuplicates { previous, next in
                    switch (previous, next) {
                    case (.failure(let first), .failure(let second)): first == second
                    default: false
                    }
                }.map { (player, $0) }
            }
        }
        await readings.prefix { _ in !Task.isCancelled }.forEach { player, result in
            switch result {
            case _ where authorized(identifier) != player.application: break
            case .success(let track):
                tracks.removeAll { $0.player.application == player.application }
                switch track {
                case let track?: tracks.insert((player, track), at: 0)
                case nil: break
                }
            case .failure(.notPermitted), .failure(.notRunning):
                tracks.removeAll { $0.player.application == player.application }
                session?.access.refreshPermissions()
            case .failure(.cancelled): break
            case .failure(let error): session?.report(error)
            }
        }
    }

    func authorize(_ bundleIdentifier: String) async {
        defer { session?.access.refreshPermissions() }
        do throws(ApplicationError) {
            let app = try ApplicationError.require(requestable(bundleIdentifier), or: .notRunning)
            let status = try await app.automationStatus()
            try ApplicationError.checkCancellation()
            switch status {
            case .notDetermined: _ = try await app.automationStatus(prompting: true)
            case .denied: _ = try await Installation.open(Permission.appleEvents.settingsURL)
            case .granted, .restricted, .unavailable: break
            }
        } catch .notRunning, .cancelled { return } catch { session?.report(error) }
    }

    func control(_ action: Playback.Action, application: String? = nil, trackIdentifier: String? = nil) async throws(ApplicationError) {
        let (player, track) = try ApplicationError.require(selected, or: .absent)
        try ApplicationError.require(application == nil || application == track.application, .itemNotFound)
        try ApplicationError.require(trackIdentifier == nil || trackIdentifier == track.trackIdentifier, .itemNotFound)
        do throws(ApplicationError) {
            let accepted = try await player.perform(action, trackIdentifier: track.trackIdentifier)
            try ApplicationError.require(accepted, .refused)
        } catch {
            switch error {
            case .notPermitted, .notRunning:
                tracks.removeAll { $0.player.application == player.application }
                session?.access.refreshPermissions()
            default: break
            }
            throw error
        }
    }
}
