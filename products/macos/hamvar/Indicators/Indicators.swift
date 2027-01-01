private import AppKit
private import AsyncAlgorithms
private import Concurrency
private import CoreAudio
internal import CoreGraphics
internal import Desktop
internal import Foundation
private import Host
internal import Hosting
private import IdentifiedCollections
private import Interface
internal import NowPlaying
internal import Observation
private import OrderedCollections
private import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct Indicator: Identifiable {
    enum Content {
        case label(String, String)
        case meter(String, Double, String)
        case device(Device)
        case low(Device, Battery)
        case track(Playback.Identity)
    }

    let id = UUID()
    let content: Content
    let event: IndicatorSettings.Event?
    let press: UUID?
    let display: Display.ID?
    let preview: Bool

    init(_ content: Content, event: IndicatorSettings.Event? = nil, press: UUID? = nil, display: Display.ID? = nil, preview: Bool = false) {
        (self.content, self.event, self.press, self.display, self.preview) = (content, event, press, display, preview)
    }

    static var microphone: Self { Self(.label(String(localized: "Microphone muted"), "microphone.slash.fill"), event: .microphone) }
    static func lock(_ enabled: Bool) -> Self { Self(.label(enabled ? String(localized: "Caps Lock on") : String(localized: "Caps Lock off"), enabled ? "capslock.fill" : "capslock"), event: .lock) }
    static func brightness(_ fraction: Double, on display: Display.ID?) -> Self { Self(.meter(String(localized: "Brightness"), fraction, "sun.max.fill"), event: .brightness, display: display) }
    static func volume(_ fraction: Double) -> Self { Self(.meter(String(localized: "Volume"), fraction, fraction > 0 ? "speaker.wave.3.fill" : "speaker.slash.fill"), event: .volume) }

    var title: String {
        switch content {
        case .label(let title, _), .meter(let title, _, _): title
        case .device(let device) where event == .listening:
            switch device.listeningMode {
            case .adaptive: String(localized: "Adaptive")
            case .noiseCancellation: String(localized: "Noise Cancellation")
            case .transparency: String(localized: "Transparency")
            case .off: String(localized: "Off")
            case nil: device.name
            }
        case .device(let device): device.name
        case .low(let device, let battery): battery.title(for: device)
        case .track(let identity): identity.title
        }
    }

    var symbol: String {
        switch content {
        case .label(_, let symbol), .meter(_, _, let symbol): symbol
        case .device(let device), .low(let device, _): device.symbol
        case .track: "music.note"
        }
    }

    func isEnabled(in session: Session) -> Bool {
        let preferences = session.store.preferences
        let settings = preferences.indicators
        return switch content {
        case _ where preview: true
        case _ where event.map(settings.includes) == false: false
        case .device(let source):
            session.devices.all[id: source.id].map { device in (!settings.nearbyOnly || device.connection != .away) && (event != .nearby || device.isLidClosed == false && device.connection != .away) }
                == true
        case .low(let source, let battery):
            settings.alert != .notification && session.devices.all[id: source.id]?.currentParts.contains { $0.part == battery.part && $0.isLow(for: source.id, in: preferences.devices) } == true
        case .track(let track):
            settings.showsTrack && settings[shows: track.application] && session.playback.current?.identity == track
                && (settings.showsOverPlayer || NSWorkspace.shared.frontmostApplication?.bundleIdentifier != track.application)
        case .label, .meter: true
        }
    }
}

@Observable final class Indicators {
    private(set) weak var session: Session?
    private var microphoneMuted: Bool?
    var isMuted: Bool { microphoneMuted == true }
    private var held: OrderedDictionary<UUID, Indicator> = [:]
    private var transient: Indicator?
    private var visible: Bool?
    private let panel = SurfacePanel<IndicatorView>(profile: .hud, theme: .panel)
    private nonisolated let keys = MediaKeys()
    let notices = NotificationDelivery(.init(asking: nil, suppressDelivered: true))

    var layerName: String? { held.values.last { $0.event == .layer }?.title }
    nonisolated func intercept(_ event: CGEvent) -> Bool { keys.intercept(event) }

    private var request: Indicator? {
        visible == true ? session.flatMap { session in transient.flatMap { $0.isEnabled(in: session) ? $0 : nil } ?? held.values.last { $0.isEnabled(in: session) } } : nil
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        defer {
            panel.dismiss(animated: false)
            held.removeAll()
            (transient, visible, self.session, microphoneMuted) = (nil, nil, nil, nil)
        }
        await withDiscardingTaskGroup { group in
            group.addTask { await self.keys.run(in: session) }
            group.addTask { await self.observeDevices(in: session) }
            group.addTask { await self.observePlayback(in: session) }
            group.addTask { await self.observeInput(in: session) }
            group.addTask { await self.observeSession(in: session) }
            group.addTask { @MainActor in
                await self.notices?.responses.filter { $0.action == .opened && !Task.isCancelled }.forEach { _ in
                    session.navigation.show(.devices)
                    session.navigation.open()
                }
            }
            await Observations { self.request }.removeDuplicates { previous, next in previous?.id == next?.id }.forEach { candidate in
                switch candidate {
                case nil: panel.dismiss(animated: visible == true)
                case let item?: await display(item, in: session)
                }
            }
            group.cancelAll()
        }
    }

    private func display(_ item: Indicator, in session: Session) async {
        let allowed =
            switch item.content {
            case .low: await session.companions.allowsAlerts
            default: await session.companions.allowsIndicators
            }
        switch request?.id {
        case let id? where id == item.id && !Task.isCancelled:
            let settings = session.store.preferences.indicators
            let view = IndicatorView(indicator: item, settings: settings, owner: self)
            panel.applyProfile(view.profile)
            let shown = allowed && panel.show(at: view.placement, content: { view })
            switch item.content {
            case _ where !shown:
                finish(item.id)
                panel.dismiss()
            case .low: settings.playSound()
            default: break
            }
        default: break
        }
    }

    private func observeSession(in session: Session) async {
        do {
            let transitions = try LoginSession.changes()
            let visibility = Observations { session.store.preferences.indicators.hidesWhenLocked }.removeDuplicates()
            await combineLatest(transitions, visibility).forEach { state, hidden in
                do {
                    let availability = try state.get().availability
                    visible = availability == .available || availability == .screenLocked && !hidden
                    transient = visible == true ? transient : nil
                } catch {
                    (visible, transient) = (false, nil)
                    session.report(error)
                }
            }
        } catch { session.report(error) }
    }

    private func observePlayback(in session: Session) async {
        let tracks = Observations { session.playback.current.flatMap { $0.isPlaying ? $0.identity : nil } }.removeDuplicates()
        await tracks.forEach { track in
            withdraw { indicator in
                switch indicator.content {
                case .track(let identity): track != identity
                default: track != nil && indicator.event == .nearby && session.store.preferences.indicators.closesOnPlayback
                }
            }
            present(track.map { .init(.track($0)) })
        }
    }

    private func observeInput(in session: Session) async {
        let mute = Observations {
            let input = try? session.devices.input?.controls.get().first { $0.direction == .input && $0.isMuted != nil }
            return try? input?.isMuted?.get()
        }.removeDuplicates()
        await mute.forEach { value in
            switch microphoneMuted {
            case nil: microphoneMuted = value
            case .some: muted(value == true)
            }
        }
    }

    // --- [REQUESTS]

    func show(_ message: String, symbol: String = "info.circle", for press: UUID? = nil) { present(Indicator(.label(message, symbol), press: press)) }

    func layer(_ name: String?, for press: UUID) {
        switch name {
        case let name?: present(Indicator(.label(name, "square.stack.3d.up"), event: .layer, press: press))
        case nil: dismiss(press)
        }
    }

    func dismiss(_ press: UUID) { held[press] = nil }

    func value(_ title: String, fraction: Double, symbol: String) { present(.init(.meter(title, fraction, symbol), event: .value)) }
    func volume(_ fraction: Double) { present(.volume(fraction)) }
    func brightness(_ fraction: Double, on display: Display.ID? = nil) { present(.brightness(fraction, on: display)) }
    func keptRoute(_ name: String) { present(.init(.label(name, "lock.fill"), event: .route)) }

    func muted(_ muted: Bool) {
        present(!isMuted && muted ? .microphone : nil)
        microphoneMuted = muted
    }

    func playing() { present(session?.playback.current.map { .init(.track($0.identity), preview: true) }) }
    func status() { preview(.connected) }

    func preview(_ event: IndicatorSettings.Event = .nearby) { present(session.map { sample(event, in: $0) }) }

    private func sample(_ event: IndicatorSettings.Event, in session: Session) -> Indicator {
        let devices = session.devices
        let selected = devices.lastUsed.flatMap { devices.all[id: $0] } ?? devices.all.first { $0.isConnected && !$0.isBuiltIn } ?? devices.mac
        let nearby = devices.all.first { $0.reading(for: .enclosure)?.isStale == false }
        let sample: Indicator? =
            switch event {
            case .connected, .disconnected: selected.map { .init(.device($0), event: event) }
            case .nearby, .removed: (nearby ?? selected).map { .init(.device($0), event: event) }
            case .listening: devices.all.first { $0.listeningMode != nil }.map { .init(.device($0), event: event) }
            case .volume: (try? AudioOutput.current)?.audibleLevel.map(Indicator.volume)
            case .brightness: MediaKeys.backlight.map { .brightness(Double($0.level), on: $0.id) }
            case .value: .init(.meter(String(localized: "Stays for"), Double(session.store.preferences.indicators.seconds) / IndicatorSettings.duration.upperBound, "timer"), event: event)
            case .lock: .lock(CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift))
            case .microphone: .microphone
            case .route: devices.output.map { .init(.label($0.name, "lock.fill"), event: event) }
            case .layer: .init(.label(layerName ?? String(localized: event.title), "square.stack.3d.up"), event: event)
            }
        return Indicator(sample?.content ?? .label(String(localized: event.title), "eye"), event: event, display: sample?.display, preview: true)
    }

    // --- [PRESENTATION]

    func present(_ indicator: Indicator?) {
        switch (session, indicator, indicator?.press) {
        case (let session?, let item?, let press?):
            held[press] = item
            transient = item.isEnabled(in: session) ? nil : transient
        case (let session?, let item?, nil) where visible != false && item.isEnabled(in: session): transient = item
        default: break
        }
    }

    func finish(_ id: UUID) { withdraw { $0.id == id } }

    func withdraw(where matches: (Indicator) -> Bool) {
        switch transient {
        case let item? where matches(item): transient = nil
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Playback {
    nonisolated struct Identity: Equatable, Sendable {
        let application: String
        let identifier: String?
        let title: String
        let artist: String?
        let album: String?
    }

    nonisolated var identity: Identity { .init(application: application, identifier: trackIdentifier, title: title, artist: artist, album: album) }
}
