internal import Encoding
private import Files
internal import Foundation
internal import HamvarIntents
private import Interface
internal import SwiftUI
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct HUDSettings: Equatable, Sendable {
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

        func description(of name: String) -> String {
            switch self {
            case .connected: String(localized: "\(name) connected")
            case .disconnected: String(localized: "\(name) disconnected")
            case .removed: String(localized: "\(name) removed from case")
            case .nearby: String(localized: "\(name) case opened")
            case .listening, .value, .volume, .brightness, .lock, .microphone, .route, .layer: name
            }
        }
    }

    enum Position: String, CaseIterable, Codable, Identifiable, Sendable {
        case left, center, right
        var id: Self { self }

        var definition: (title: LocalizedStringResource, anchor: UnitPoint) {
            switch self {
            case .left: ("Left", .topLeading)
            case .center: ("Center", .top)
            case .right: ("Right", .topTrailing)
            }
        }
    }

    enum Alert: String, CaseIterable, Codable, Identifiable, Sendable {
        case indicator, circular, notification
        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .indicator: "Indicator"
            case .circular: "Circular"
            case .notification: "Notification"
            }
        }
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
    var seconds = Int(Theme.panel.motion.noticeDuration / .seconds(1)) { didSet { seconds = Int(Double(seconds)[within: Self.duration]) } }
    var closesOnPlayback = true
    var closesIfUnused = false
    var hidesWhenLocked = true
    var replacesVolume = false
    var alert: Alert = .indicator
    var sound: URL? = nil
    var charged = false
    var firmware = true
    var showsTrack = true
    var showsOverPlayer = false
    var largeTrack = false
    var trackSeconds = Int(Theme.panel.motion.noticeDuration / .seconds(1)) { didSet { trackSeconds = Int(Double(trackSeconds)[within: Self.trackDuration]) } }
    var interval = Snapshot.Track.Skip.fifteen
    var artworkDepth = true
    var excludedApps: Set<String> = []
    var nearbyOnly = false
    var allowsEmptyCase = true

    subscript(shows application: String) -> Bool {
        get { !excludedApps.contains(application) }
        set { excludedApps[contains: application] = !newValue }
    }

    func includes(_ event: Event) -> Bool { events.contains(event) || requires(event) }
    func requires(_ event: Event) -> Bool { replacesVolume && (event == .volume || event == .brightness) }

    @concurrent static func sounds(in domains: FileManager.SearchPathDomainMask = .systemDomainMask) async throws(FileError) -> [URL] {
        let files = FileManager.default
        return try files.urls(for: .libraryDirectory, in: domains).flatMap { library throws(FileError) in
            let directory = library.appending(component: "Sounds")
            return try FileError.ifPresent(directory) {
                try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentTypeKey], options: [.skipsHiddenFiles]).filter { file in
                    try file.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .audio) == true
                }
            } ?? []
        }.sorted(using: KeyPathComparator(\.lastPathComponent, comparator: .localizedStandard))
    }
}
