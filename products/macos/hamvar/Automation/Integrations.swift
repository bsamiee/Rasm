private import Algorithms
private import AppIntents
private import AppKit
private import AsyncAlgorithms
private import Color
private import Concurrency
private import Encoding
private import Files
internal import Foundation
private import HamvarIntents
private import Host
private import IdentifiedCollections
private import Imaging
private import Logging
private import NowPlaying
internal import Observation
private import Tagged
private import UniformTypeIdentifiers
private import WidgetKit

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Integrations {
    private nonisolated struct Cover: Equatable, Sendable {
        let source: Data
        let pixels: Int

        @concurrent func thumbnail() async -> Data? {
            do { return try await ImageSource.data(source).decode(longestSide: pixels).encoded(as: ImageEncoding(type: .heic, metadata: .remove)) } catch {
                Logger.current.debug("Could not prepare widget artwork", error: error)
                return nil
            }
        }
    }

    var silenced = (indicators: false, alerts: false)
    @ObservationIgnored private weak var active: Session?
    @ObservationIgnored private var widgets: DocumentModel<Snapshot>?
    @ObservationIgnored private var cover: (request: Cover, thumbnail: Data?)?
    private let writes = AsyncLock()

    private var focus: IndicatorFilter? {
        get async {
            do { return try await IndicatorFilter.current } catch SetFocusFilterIntentError.notFound { return nil } catch where error.isCancellation { return nil } catch {
                Logger.current.error("Could not read the active Focus filter", error: error)
                return nil
            }
        }
    }

    func register() {
        let commands = Commands(
            options: { [weak self] (catalog: Commands.Catalog) throws(CancellationError) in
                try CancellationError.checkCancellation()
                return try CancellationError.require(self?.active, or: .cancelled).catalog(catalog).map { ($0.id, $0.title) }
            },
            perform: { [weak self] request in
                try Task.checkCancellation()
                let session = try CommandError.require(self?.active, or: .unavailable)
                do throws(CommandError) { try await session.execute(request) } catch where error.isCancellation { throw CancellationError() }
            })
        let scripting = ScriptCommand.Handler { [weak self] request async throws(CommandError) in
            let session = try CommandError.require(self?.active, or: .unavailable)
            try CommandError.require(session.settings.appleScript, .disabled)
            try await session.execute(request)
        }
        unsafe AppDependencyManager.shared.add(dependency: commands)
        unsafe AppDependencyManager.shared.add(dependency: scripting)
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        let filter = await focus
        silenced = (filter?.silencesIndicators == true, filter?.silencesAlerts == true)
        active = session
        do throws(FileError) { widgets = DocumentModel(.file(try Snapshot.location()), initial: Snapshot(devices: [], track: nil), options: .init(replacesInvalidContents: true)) } catch {
            session.report(error)
        }
        async let mappings: Void = session.serveMappings()
        async let measurements: Void = session.serveMeasurements()
        async let snapshots: Void = Observations { (session.snapshot, session.settings.widgetLifetime) }.removeDuplicates { $0 == $1 }.forEachLatest { @MainActor [self] value, lifetime in
            await publish(value, for: lifetime, in: session)
            let renewal = lifetime > 0 ? Duration.seconds(lifetime / 2) : nil
            await renewal.map { AsyncTimerSequence(interval: $0, clock: ContinuousClock()) }?.forEach { _ in await publish(value, for: lifetime, in: session) }
        }
        let macros = Observations { Dictionary(uniqueKeysWithValues: session.store.macros.entries.map { ($0.id, $0.known.name) }) }
        await macros.removeDuplicates().forEach { _ in Shortcuts.updateAppShortcutParameters() }
        active = nil
        _ = await (mappings, measurements, snapshots)
        do throws(FileError) { try await withTaskCancellationShield { () async throws(FileError) in try await writes.withLock { () async throws(FileError) in try await widgets?.retire() } } } catch {
            session.report(error)
        }
        widgets = nil
    }

    private func publish(_ snapshot: Snapshot, for lifetime: TimeInterval, in session: Session) async {
        do throws(FileError) {
            try await writes.withLock { () async throws(FileError) in
                try FileError.require(active === session, .cancelled)
                var next = snapshot
                let current = Dictionary(
                    next.devices.map { device in (device.id, Dictionary(device.controls.lazy.flatMap(\.choices).map { ($0.id, $0.identifier) }, uniquingKeysWith: { first, _ in first })) },
                    uniquingKeysWith: { first, _ in first })
                session.settings.controlIdentifiers.merge(current) { prior, observed in prior.merging(observed, uniquingKeysWith: { _, latest in latest }) }
                next.track?.artwork = try await thumbnail(of: next.track?.artwork)
                next.validity = DateInterval(start: .now, duration: max(.zero, lifetime))
                try await widgets?.publish(next)
            }
        } catch { session.report(error) }
    }

    private func thumbnail(of artwork: Data?) async throws(FileError) -> Data? {
        let size = try Snapshot.Track.coverSize()
        let pixels = NSScreen.screens.map { screen in Int(((size ?? min(screen.visibleFrame.width, screen.visibleFrame.height)) * screen.backingScaleFactor).rounded(.up)) }.max()
        let request = artwork.flatMap { source in pixels.map { Cover(source: source, pixels: $0) } }
        switch request {
        case cover?.request: return cover?.thumbnail
        case nil:
            cover = nil
            return nil
        case let request?:
            let thumbnail = await request.thumbnail()
            try FileError.checkCancellation()
            cover = (request, thumbnail)
            return thumbnail
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DocumentModel<Snapshot> {
    fileprivate func retire() async throws(FileError) { try await publish(value.retired) }

    fileprivate func publish(_ next: Snapshot) async throws(FileError) {
        try await save({ _ in next }, publishing: { previous in next.changes(since: previous).forEach { kind in WidgetCenter.shared.reloadTimelines(ofKind: kind.rawValue) } })
    }
}

extension Session {
    fileprivate var snapshot: Snapshot {
        let preferences = store.devices
        let identifiers = settings.controlIdentifiers
        let (others, favorite) = devices.all.filter { !$0.isBuiltIn || $0.kind == .mac || !$0.batteries.isEmpty }.partitioned { $0.id == preferences.favorite }
        let visible = (favorite + others).map { $0.snapshot(using: preferences, identifiers: identifiers[$0.id.rawValue] ?? [:]) }
        let output = devices.output.map { output in (name: output.name, symbol: devices.all.first { $0.endpoint == output }?.symbol ?? output.symbol) }
        return Snapshot(devices: visible, track: playback.current.map { $0.snapshot(through: output, skippingBy: settings.indicators.interval) })
    }
}

extension Playback {
    fileprivate func snapshot(through output: (name: String, symbol: String)?, skippingBy interval: Snapshot.Track.Skip) -> Snapshot.Track {
        let clock = position.flatMap { position in
            elapsed(at: position.date).map { elapsed in isPlaying && position.rate == 1 ? Snapshot.Track.Position.started(position.date.addingTimeInterval(-elapsed)) : .elapsed(elapsed) }
        }
        return Snapshot.Track(
            application: application, identifier: trackIdentifier, title: title, artist: artist, artwork: artwork, output: output?.name, outputSymbol: output?.symbol,
            duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, position: clock, isPlaying: isPlaying, skip: interval)
    }
}

extension Device {
    fileprivate func snapshot(using settings: DeviceSettings, identifiers: [Snapshot.Device.Control.Selection: UUID]) -> Snapshot.Device {
        let levels = batteries.map { part -> Snapshot.Device.Battery in
            let tone: Snapshot.Device.Battery.Tone =
                switch part.tone(low: settings.alerts(for: id, battery: part).low) {
                case .destructive: .low
                case .warning: .warning
                default: .normal
                }
            return .init(id: part.part, level: part.level, tone: tone, isCharging: part.isCharging, isStale: part.isStale)
        }
        let controls = controls.map { control in
            let choices = control.choices.filter { $0.isAvailable || $0.id == control.selected }
            return Snapshot.Device.Control(id: control.id, selected: control.selected, choices: choices.map { .init(id: $0.id, identifier: identifiers[$0.id] ?? UUID(), name: $0.name) })
        }
        return .init(
            id: id.rawValue, name: name, symbol: symbol, connection: entry.connection, isAvailable: true, connectionTarget: connectionTarget, summary: battery?.part, batteries: levels,
            controls: controls.filter { !$0.choices.isEmpty })
    }
}
