public import AppIntents
private import Encoding
private import Files
public import Foundation
private import MemberwiseInit
private import Security
private import WidgetKit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Snapshot: Codable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case batteries
        case device
        case nowPlaying
    }

    @MemberwiseInit(.public) public struct Device: Codable, Equatable, Identifiable, Sendable {
        public enum Connection: String, Codable, Sendable {
            case connected
            case nearby
            case away
            case unavailable

            public var title: LocalizedStringResource {
                switch self {
                case .connected: "Connected"
                case .nearby: "Nearby"
                case .away: "Out of range"
                case .unavailable: "Last seen"
                }
            }
        }

        @MemberwiseInit(.public) public struct Battery: Codable, Equatable, Identifiable, Sendable {
            public enum Part: String, Codable, Sendable {
                case unit, right, left, enclosure

                public var label: (title: LocalizedStringResource, symbol: String)? {
                    switch self {
                    case .unit: nil
                    case .left: ("Left", "airpods.pro.left")
                    case .right: ("Right", "airpods.pro.right")
                    case .enclosure: ("Case", "airpods.pro.chargingcase.wireless.fill")
                    }
                }
            }
            public enum Tone: String, Codable, Sendable { case low, warning, normal }

            public let id: Part
            public let level: Double
            public let tone: Tone
            public let charging: Bool?
            public let stale: Bool
        }

        @MemberwiseInit(.public) public struct Control: Codable, Equatable, Identifiable, Sendable {
            public enum Kind: String, Codable, AppEnum, Sendable {
                case listening
                case computer
                case memory
                case profile

                public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Device Control")
                public static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.listening: "Listening", .computer: "Computer", .memory: "Profile Mode", .profile: "Onboard Profile"]
            }

            @MemberwiseInit(.public) public struct Choice: Codable, Equatable, Identifiable, Sendable {
                public let id: Int
                public let name: String
            }

            public let id: Kind
            public let selected: Int?
            public let choices: [Choice]
        }

        public let id: UUID
        public let name: String
        public let symbol: String
        public let connection: Connection
        public let canToggleConnection: Bool
        public let summary: Battery.Part?
        public let batteries: [Battery]
        public let controls: [Control]

        public var battery: Battery? { batteries.first { $0.id == summary } }
        public var connected: Bool { connection == .connected }
    }

    @MemberwiseInit(.public) public struct Track: Codable, Equatable, Sendable {
        public enum Position: Codable, Equatable, Sendable {
            case started(Date)
            case elapsed(TimeInterval)
        }

        public static let coverSize: CGFloat = 300

        public let application: String
        public let identifier: String?
        public let title: String
        public let artist: String?
        public var artwork: Data?
        public let output: String?
        public let duration: TimeInterval?
        public let position: Position?
        public let playing: Bool
        public let skip: Int
    }

    private enum StorageError: LocalizedError {
        case group
        case container(String)

        var errorDescription: String? {
            switch self {
            case .group: "Hamvar and its widgets need the same signed application group."
            case .container(let group): "The shared container for \(group) is unavailable."
            }
        }
    }

    public let devices: [Device]
    public var track: Track?

    private static let file = Result { () throws(StorageError) -> JSONFile<Self> in
        let groups = SecTaskCreateFromSelf(nil).flatMap { task in SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) } as? [String]
        let group = try StorageError.require(groups?.first, or: .group)
        let container = try StorageError.require(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group), or: .container(group))
        return JSONFile(container.appending(component: "snapshot.json"))
    }

    public static func read() throws(any Error) -> Self? { try file.get().read() }

    public func publish(replacing previous: Self?) throws(any Error) {
        try Self.file.get().write(self)
        let matches = previous?.devices.lazy.filter { $0.summary != nil }.elementsEqual(devices.lazy.filter { $0.summary != nil }) { left, right in
            left.id == right.id && left.name == right.name && left.symbol == right.symbol && left.summary == right.summary && left.batteries == right.batteries
        }
        let changes: [Kind?] = [matches != true ? .batteries : nil, previous?.devices != devices ? .device : nil, previous == nil || previous?.track != track ? .nowPlaying : nil]
        changes.compactMap { $0?.rawValue }.forEach(WidgetCenter.shared.reloadTimelines(ofKind:))
    }

    public func retire() throws(any Error) {
        let retained = devices.map { device in
            let batteries = device.batteries.map { Device.Battery(id: $0.id, level: $0.level, tone: $0.tone, charging: nil, stale: true) }
            return Device(id: device.id, name: device.name, symbol: device.symbol, connection: .unavailable, canToggleConnection: false, summary: device.summary, batteries: batteries, controls: [])
        }
        try Self(devices: retained, track: nil).publish(replacing: self)
    }
}

public struct DeviceEntity: AppEntity {
    public struct Query: EntityStringQuery, EnumerableEntityQuery {
        public init() {}

        public func allEntities() throws(any Error) -> [DeviceEntity] {
            try Task.checkCancellation()
            return try Snapshot.read()?.devices.map(DeviceEntity.init) ?? []
        }

        public func entities(for identifiers: [UUID]) throws(any Error) -> [DeviceEntity] {
            let devices = try Dictionary(allEntities().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return identifiers.compactMap { devices[$0] }
        }

        public func entities(matching text: String) throws(any Error) -> [DeviceEntity] { try allEntities().filter { $0.name.localizedStandardContains(text) } }
    }

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Device")
    public static let defaultQuery = Query()

    public let id: UUID
    @Property(title: "Name") public var name: String
    @Property(title: "Connected") public var connected: Bool?
    @Property(title: "Battery Level") public var level: Double?
    private let status: Snapshot.Device.Connection
    private let symbol: String

    public init(_ device: Snapshot.Device) {
        id = device.id
        status = device.connection
        symbol = device.symbol
        name = device.name
        connected = device.connection == .unavailable ? nil : device.connected
        level = device.battery.flatMap { $0.stale ? nil : $0.level }
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: status.title, image: .init(systemName: symbol)) }
}
