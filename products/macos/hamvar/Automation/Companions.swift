private import Algorithms
private import AppIntents
private import AppKit
private import AsyncAlgorithms
private import Color
private import Concurrency
private import Encoding
internal import Foundation
private import HIDDevices
internal import HamvarIntents
private import Host
private import IdentifiedCollections
private import Imaging
private import Logging
private import NowPlaying
private import Observation
private import Tagged
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

final class Companions {
    private weak var active: Session?
    private let commands = Deferred<Commands, Never>()
    private let writes = AsyncLock()
    private var published: (artwork: Data?, pixels: Int?, output: Snapshot)?

    private var focus: IndicatorFilter? {
        get async {
            do { return try await IndicatorFilter.current } catch SetFocusFilterIntentError.notFound { return nil } catch is CancellationError { return nil } catch {
                Logger.current.error("Could not read the active Focus filter", error: error)
                return nil
            }
        }
    }

    var allowsIndicators: Bool { get async { await focus?.indicators != true && !Task.isCancelled } }
    var allowsAlerts: Bool { get async { await focus?.alerts != true && !Task.isCancelled } }

    func register() {
        unsafe AppDependencyManager.shared.add(dependency: { @Sendable [commands] () async throws(any Error) -> Commands in try await commands.value() })
        ScriptCommand.receive = { [weak self, commands] request in
            let handler = try await commands.value()
            let session = try CommandError.require(self?.active, or: .unavailable)
            try CommandError.require(session.store.preferences.indicators.appleScript, .disabled)
            try await handler.perform(request)
        }
    }

    func run(in session: Session) async {
        active = session
        let handler = Commands(
            options: { [weak self] (catalog: Commands.Catalog) throws(CancellationError) in
                try CancellationError.checkCancellation()
                let session = try CancellationError.require(self?.active, or: .cancelled)
                return session.catalog(catalog).map { ($0.id, $0.title) }
            },
            perform: { [weak self] request in
                try Task.checkCancellation()
                let session = try CommandError.require(self?.active, or: .unavailable)
                try await session.execute(request)
                try Task.checkCancellation()
                await self?.publish(session.snapshot, in: session)
            })
        commands.resolve(handler)
        async let service: Void = LabService().run(in: session)
        let updates = Observations { session.snapshot }
        async let snapshots: Void = updates.forEach { next in await self.publish(next, in: session) }
        let macros = Observations { session.store.preferences.macros.macros.map { (id: $0.id, name: $0.name) } }
        let changes = macros.removeDuplicates { previous, current in previous.elementsEqual(current) { old, new in old.id == new.id && old.name == new.name } }
        await changes.forEach { _ in Shortcuts.updateAppShortcutParameters() }
        active = nil
        ScriptCommand.receive = nil
        _ = await (service, snapshots)
        await withTaskCancellationShield {
            do { try await writes.withLock { do { try await Self.retire(exchange(&published, with: nil)?.output) } catch { session.report(error) } } } catch { session.report(error) }
        }
    }

    // --- [PUBLICATION]

    private func publish(_ next: Snapshot, in session: Session) async {
        do {
            try await writes.withLock { () async throws(CancellationError) in
                try CancellationError.require(active === session, .cancelled)
                let scale = NSScreen.screens.lazy.map(\.backingScaleFactor).max()
                let pixels = scale.map { Int((Snapshot.Track.coverSize * $0).rounded(.up)) }
                let cached = published?.pixels == pixels && published?.artwork == next.track?.artwork
                do { published = (next.track?.artwork, pixels, try await Self.store(next, replacing: published?.output, cached: cached, pixels: pixels)) } catch { session.report(error) }
            }
        } catch { session.report(error) }
    }

    @concurrent private nonisolated static func store(_ input: Snapshot, replacing previous: Snapshot?, cached: Bool, pixels: Int?) async throws(any Error) -> Snapshot {
        var output = input
        output.track?.artwork =
            switch (input.track?.artwork, pixels) {
            case (nil, _), (_, nil): nil
            case _ where cached: previous?.track?.artwork
            case (let data?, let side?): await thumbnail(data, size: side)
            }
        try Task.checkCancellation()
        let changed = output == previous ? nil : output
        try changed?.publish(replacing: previous)
        return output
    }

    private nonisolated static func thumbnail(_ data: Data, size: Int) async -> Data? {
        do {
            let cover = try await ImageSource.data(data).decode(longestSide: size)
            return try cover.encoded(as: ImageEncoding(type: .heic, metadata: .remove))
        } catch {
            Logger.current.debug("Could not prepare widget artwork", error: error)
            return nil
        }
    }

    @concurrent private nonisolated static func retire(_ snapshot: Snapshot?) async throws(any Error) { try snapshot?.retire() }
}

nonisolated enum CommandError: LocalizedError {
    case disabled
    case unavailable
    case parameters
    case unknown(String)
    case ambiguous(String)
    case control

    var errorDescription: String? {
        switch self {
        case .disabled: "Enable AppleScript in Visual Indicators to run commands."
        case .unavailable: "Hamvar is no longer running."
        case .parameters: "Supply the command’s requested name and value."
        case .unknown(let name): "Unavailable choice “\(name)”."
        case .ambiguous(let name): "More than one choice matches “\(name)”. Choose a unique name or identifier."
        case .control: "This control is no longer available on the selected device."
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    fileprivate func catalog(_ source: Commands.Catalog) -> [(id: String, title: String, action: ActionValue)] {
        switch source {
        case .actions: actionOptions
        case .macros: store.preferences.macros.macros.map { ($0.id.uuidString, $0.name, .sequence($0.id)) }
        case .configurations:
            store.configurations.map { url in
                let name = url.deletingPathExtension().lastPathComponent
                return (name, name, .configuration(name))
            }
        }
    }

    private func resolve(_ source: Commands.Catalog, name: String) throws(CommandError) -> ActionValue {
        let choices = catalog(source)
        let key = source == .macros ? UUID(uuidString: name)?.uuidString ?? name : name
        let exact = choices.filter { $0.id == key }
        let matches = exact.isEmpty ? choices.filter { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame } : exact
        try CommandError.require(matches.count < 2, .ambiguous(name))
        return try CommandError.require(matches.first?.action, or: .unknown(name))
    }

    fileprivate func execute(_ request: Commands.Request) async throws(any Error) {
        switch request {
        case .panel: try await actions.perform(.panel)
        case .run(let source, let name): try await actions.perform(resolve(source, name: name))
        case .variable(let name, let value):
            try CommandError.require(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, .parameters)
            try await actions.perform(.variable(name, value))
        case .connection(let id, let connect): try await actions.perform(connect ? .connect(id) : .disconnect(id))
        case .control(let id, let kind, let selection):
            let device = try CommandError.require(devices.all[id: Device.ID(rawValue: id)], or: .control)
            try await devices.select(selection, for: kind, on: device)
        case .playback(let control, let application, let trackIdentifier):
            let skip = Duration.seconds(store.preferences.indicators.skip)
            let command: Playback.Action =
                switch control {
                case .pause: .pause
                case .play: .resume
                case .back: .skip(by: .zero - skip)
                case .forward: .skip(by: skip)
                }
            try await playback.control(command, application: application, trackIdentifier: trackIdentifier)
        }
    }

    fileprivate var snapshot: Snapshot {
        let preferences = store.preferences.devices
        let devices = self.devices.all.filter { !$0.isBuiltIn || $0.kind == .mac || !$0.batteries.isEmpty }
        let (others, favorite) = devices.partitioned { $0.id == preferences.favorite }
        let visible = (favorite + others).map { $0.snapshot(using: preferences) }
        let track = playback.current.map { item in
            let position = item.position.flatMap { position in
                item.elapsed(at: position.date).map { elapsed -> Snapshot.Track.Position in
                    let anchor = position.date.timeIntervalSinceReferenceDate - elapsed
                    return item.isPlaying && position.rate == 1 ? .started(Date(timeIntervalSinceReferenceDate: anchor.rounded())) : .elapsed(elapsed)
                }
            }
            return Snapshot.Track(
                application: item.application, identifier: item.trackIdentifier, title: item.title, artist: item.artist, artwork: item.artwork, output: self.devices.output?.name,
                duration: item.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, position: position, playing: item.isPlaying, skip: store.preferences.indicators.skip)
        }
        return Snapshot(devices: visible, track: track)
    }
}

extension Devices {
    fileprivate func select(_ selection: Int, for kind: Snapshot.Device.Control.Kind, on device: Device) async throws(any Error) {
        let control = try CommandError.require(device.controls.first { $0.id == kind }, or: .control)
        try CommandError.require(control.choices.contains { $0.id == selection }, .control)
        switch kind {
        case .listening:
            let mode = try CommandError.require(UInt32(exactly: selection).flatMap(AudioDevice.ListeningMode.init(rawValue:)), or: .control)
            try await setListeningMode(mode, for: device.id)
        case .computer:
            let host = try CommandError.require(device.hosts?.hosts.first { Int($0.index) == selection }, or: .control)
            try await selectHost(host, for: device.id)
        case .memory:
            let mode = try CommandError.require(UInt8(exactly: selection).flatMap(HIDPP.Onboard.Mode.init(rawValue:)), or: .control)
            try await setOnboard(mode, for: device)
        case .profile:
            let slot = try CommandError.require(selection == control.selected ? nil : UInt8(exactly: selection), or: .control)
            try await selectProfile(slot, for: device)
        }
    }
}

extension Battery.Part {
    var snapshot: Snapshot.Device.Battery.Part {
        switch self {
        case .right: .right
        case .left: .left
        case .enclosure: .enclosure
        case .combined, .single: .unit
        }
    }
}

extension Device {
    fileprivate var controls: [Snapshot.Device.Control] {
        let audio = listeningMode.map { current -> Snapshot.Device.Control in
            let modes = (try? listening?.requestableModes) ?? []
            let order: [AudioDevice.ListeningMode] = [.off, .transparency, .adaptive, .noiseCancellation]
            let choices = order.filter { current == $0 || modes.contains($0) }.map { mode -> Snapshot.Device.Control.Choice in
                let name: LocalizedStringResource =
                    switch mode {
                    case .off: "Off"
                    case .transparency: "Transparency"
                    case .adaptive: "Adaptive"
                    case .noiseCancellation: "Noise Cancellation"
                    }
                return .init(id: Int(mode.rawValue), name: String(localized: name))
            }
            return .init(id: .listening, selected: Int(current.rawValue), choices: choices)
        }
        let computers = hosts.map { hosts -> Snapshot.Device.Control in
            let choices = hosts.hosts.filter { host in host.index < hosts.count && (host.index == hosts.current || (try? host.details.get().paired) != false) }.map {
                host -> Snapshot.Device.Control.Choice in
                let index = Int(host.index)
                let name = host.index == hosts.current ? String(localized: "This Mac") : try? host.name?.get()
                return .init(id: index, name: name ?? String(localized: "Computer \(index + 1)"))
            }
            return .init(id: .computer, selected: Int(hosts.current), choices: choices)
        }
        let memory = onboard?.mode.map { current -> Snapshot.Device.Control in
            let choices = HIDPP.Onboard.Mode.allCases.map { mode -> Snapshot.Device.Control.Choice in
                let name: LocalizedStringResource =
                    switch mode {
                    case .host: "Computer"
                    case .onboard: "Onboard"
                    }
                return .init(id: Int(mode.rawValue), name: String(localized: name))
            }
            return .init(id: .memory, selected: Int(current.rawValue), choices: choices)
        }
        let profile = onboard.map { state -> Snapshot.Device.Control in
            let (selected, slots) = state.profileChoices
            return .init(id: .profile, selected: selected.map { Int($0) }, choices: slots.map { .init(id: Int($0), name: $0.formatted()) })
        }
        return [endpoint == nil ? nil : audio, computers, memory, profile].compactMap(\.self).filter { !$0.choices.isEmpty }
    }

    fileprivate func snapshot(using settings: DeviceSettings) -> Snapshot.Device {
        let summary = battery?.part
        let levels = batteries.lazy.filter { $0.part == summary || $0.part.snapshot != .unit }.map { part -> Snapshot.Device.Battery in
            let low = settings.alerts(for: id, battery: part).low
            let tone: Snapshot.Device.Battery.Tone =
                switch part.tone(low: low) {
                case .destructive: .low
                case .warning: .warning
                default: .normal
                }
            return .init(id: part.part.snapshot, level: part.level, tone: tone, charging: part.charging, stale: part.isStale)
        }
        let state: Snapshot.Device.Connection =
            switch connection {
            case .connected: .connected
            case .nearby: .nearby
            case .away: .away
            }
        return .init(id: id.rawValue, name: name, symbol: symbol, connection: state, canToggleConnection: canToggleConnection, summary: summary?.snapshot, batteries: Array(levels), controls: controls)
    }
}
