private import AppKit
internal import CasePaths
internal import Desktop
private import Files
internal import Foundation
internal import Host
private import IdentifiedCollections
private import Interface
internal import NowPlaying
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

struct HUDRequest: Identifiable {
    @CasePathable enum Content {
        case label(String, String)
        case meter(String, Double, String)
        case device(Device)
        case low(Device, Battery)
        case track(Playback.Identity)
    }

    let id = UUID()
    let content: Content
    let event: HUDSettings.Event?
    let press: UUID?
    let display: Display.ID?
    let preview: Bool

    init(_ content: Content, event: HUDSettings.Event? = nil, press: UUID? = nil, display: Display.ID? = nil, preview: Bool = false) {
        (self.content, self.event, self.press, self.display, self.preview) = (content, event, press, display, preview)
    }

    static var microphone: Self { Self(.label(String(localized: "Microphone muted"), Theme.panel.symbols.mutedMicrophone.name), event: .microphone) }
    static func route(_ name: String) -> Self { Self(.label(name, Theme.panel.symbols.locked.name), event: .route) }
    static func layer(_ name: String, for press: UUID? = nil) -> Self { Self(.label(name, Theme.panel.symbols.layers.name), event: .layer, press: press) }

    static func lock(_ isEnabled: Bool) -> Self {
        let (title, symbol) = isEnabled ? (String(localized: "Caps Lock on"), "capslock.fill") : (String(localized: "Caps Lock off"), "capslock")
        return Self(.label(title, symbol), event: .lock)
    }

    static func brightness(_ fraction: Double, on display: Display.ID?) -> Self { Self(.meter(String(localized: "Brightness"), fraction, "sun.max.fill"), event: .brightness, display: display) }

    static func volume(_ fraction: Double) -> Self { Self(.meter(String(localized: "Volume"), fraction, fraction > 0 ? "speaker.wave.3.fill" : "speaker.slash.fill"), event: .volume) }

    var label: (title: String, symbol: String) {
        switch content {
        case .label(let title, let symbol), .meter(let title, _, let symbol): (title, symbol)
        case .device(let device): (event == .listening ? device.listeningMode.map { String(localized: $0.title) } ?? device.name : device.name, device.symbol)
        case .low(let device, let battery): (battery.title(for: device), device.symbol)
        case .track(let identity): (identity.title, "music.note")
        }
    }

    func isEnabled(in session: Session) -> Bool {
        let settings = session.settings.indicators
        let silenced = session.integrations.silenced
        return switch content {
        case .low: !silenced.alerts && (preview || settings.alert != .notification && isCurrent(in: session, under: settings))
        case .label, .meter, .device, .track: !silenced.indicators && (preview || event.map(settings.includes) != false && isCurrent(in: session, under: settings))
        }
    }

    private func isCurrent(in session: Session, under settings: HUDSettings) -> Bool {
        switch content {
        case .label, .meter: return true
        case .device(let source):
            let device = session.devices.all[id: source.id]
            let isReachable = device.map { $0.connection != .away } == true
            return device != nil && (isReachable || !settings.nearbyOnly && event != .nearby) && (event != .nearby || device?.isLidClosed == false)
        case .low(let source, let battery): return session.devices.all[id: source.id]?.reading(for: battery.part)?.isLow(for: source.id, in: session.store.devices) == true
        case .track(let track):
            let isCovered = settings.showsOverPlayer || NSWorkspace.shared.frontmostApplication?.bundleIdentifier != track.application
            return settings.showsTrack && settings[shows: track.application] && session.playback.current(matching: track) != nil && isCovered
        }
    }
}

struct HUDQueue {
    private(set) var held: OrderedDictionary<UUID, HUDRequest> = [:]
    private(set) var transient: HUDRequest?

    mutating func admit(_ request: HUDRequest?, isEnabled: Bool, isVisible: Bool) {
        switch (request, request?.press) {
        case (let item?, let press?):
            held[press] = nil
            held[press] = item
            transient = isEnabled ? nil : transient
        case (let item?, nil): transient = isEnabled && isVisible ? item : transient
        case (nil, _): transient = transient.flatMap { isVisible ? $0 : nil }
        }
    }

    mutating func release(_ press: UUID) { held[press] = nil }
    mutating func withdraw(where matches: (HUDRequest) -> Bool) { transient = transient.flatMap { matches($0) ? nil : $0 } }
    func current(where isEnabled: (HUDRequest) -> Bool) -> HUDRequest? { transient.flatMap { isEnabled($0) ? $0 : nil } ?? held.values.last(where: isEnabled) }
}
