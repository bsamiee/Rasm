internal import Encoding
internal import Foundation
private import Interface

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct IndicatorSettings: Equatable, Sendable {
    enum Event: String, CaseIterable, Codable, Hashable, Sendable {
        case connected, disconnected, nearby, removed, listening, value, volume, brightness, lock, microphone, route, layer

        var title: LocalizedStringResource {
            switch self {
            case .connected: "A device connects"
            case .disconnected: "A device disconnects"
            case .nearby: "A case opens nearby"
            case .removed: "A bud leaves its case"
            case .listening: "The listening mode changes"
            case .value: "A value changes"
            case .volume: "The volume changes"
            case .brightness: "The brightness changes"
            case .lock: "A lock key changes"
            case .microphone: "The microphone mutes"
            case .route: "An audio route is kept"
            case .layer: "A layer is held"
            }
        }
    }

    enum Position: String, CaseIterable, Codable, Identifiable, Sendable {
        case left, center, right
        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .left: "Left"
            case .center: "Center"
            case .right: "Right"
            }
        }
    }

    enum Alert: String, CaseIterable, Codable, Identifiable, Sendable {
        case indicator, ring, notification
        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .indicator: "Indicator"
            case .ring: "Ring"
            case .notification: "Notification"
            }
        }
    }

    enum Sound: String, CaseIterable, Codable, Sendable {
        case glass = "Glass"
        case ping = "Ping"
        case tink = "Tink"
    }

    enum Skip: Int, CaseIterable, Codable, Sendable {
        case fifteen = 15
        case thirty = 30
    }

    static let duration = 1.0...10.0
    static let trackDuration = 2.0...30.0

    var events: Set<Event> = Set(Event.allCases).subtracting([.volume, .brightness])
    var position: Position = .center
    var large = true
    var notch = false
    var glass = true
    var largeNumbers = false
    var reduceTransparency = false
    var reduceMotion = false
    var seconds = 3 { didSet { seconds = Int(Double(seconds)[within: Self.duration]) } }
    var closesOnPlayback = true
    var closesIfUnused = false
    var hidesWhenLocked = true
    var replacesVolume = false
    var alert: Alert = .indicator
    var sound: Sound? = nil
    var charged = false
    var firmware = true
    var showsTrack = true
    var showsOverPlayer = false
    var largeTrack = false
    var trackSeconds = 3 { didSet { trackSeconds = Int(Double(trackSeconds)[within: Self.trackDuration]) } }
    var interval = Skip.fifteen
    var skip: Int { interval.rawValue }
    var artworkDepth = true
    var excludedApps: Set<String> = []
    var nearbyOnly = false
    var allowsEmptyCase = true
    var appleScript = true

    subscript(shows application: String) -> Bool {
        get { !excludedApps.contains(application) }
        set { excludedApps[contains: application] = !newValue }
    }

    func includes(_ event: Event) -> Bool { events.contains(event) || requires(event) }
    func requires(_ event: Event) -> Bool { replacesVolume && (event == .volume || event == .brightness) }
}
