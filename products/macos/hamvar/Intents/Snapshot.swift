public import AppIntents
private import Encoding
public import Files
public import Foundation
public import HIDDevices
public import Host
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Snapshot: Codable, Equatable, Sendable {
    public static let appSymbol = "computermouse"

    public enum Kind: String, Sendable {
        case batteries
        case device
        case nowPlaying
        case panelControl
    }

    @MemberwiseInit(.public) public struct Device: Codable, Equatable, Identifiable, Sendable {
        @MemberwiseInit(.public) public struct Battery: Codable, Equatable, Identifiable, Sendable {
            public enum Tone: String, Codable, Sendable { case low, warning, normal }

            public let id: BatteryLevel.Part
            public let level: Double
            public let tone: Tone
            public let isCharging: Bool?
            public let isStale: Bool
        }

        @MemberwiseInit(.public) public struct Control: Codable, Equatable, Identifiable, Sendable {
            public enum Kind: String, Codable, Sendable {
                case listening
                case computer
                case memory
                case profile

                public var title: LocalizedStringResource {
                    switch self {
                    case .listening: .init("Listening", bundle: .module)
                    case .computer: .init("Computer", bundle: .module)
                    case .memory: .init("Profile Mode", bundle: .module)
                    case .profile: .init("Onboard Profile", bundle: .module)
                    }
                }
            }

            public enum Selection: Codable, Hashable, Sendable {
                case listening(AudioDevice.ListeningMode)
                case computer(UInt8)
                case memory(HIDPP.Onboard.Mode)
                case profile(UInt8)

                public var kind: Kind {
                    switch self {
                    case .listening: .listening
                    case .computer: .computer
                    case .memory: .memory
                    case .profile: .profile
                    }
                }
            }

            @MemberwiseInit(.public) public struct Choice: Codable, Equatable, Identifiable, Sendable {
                public let id: Selection
                public let identifier: UUID
                public let name: String
            }

            public let id: Kind
            public let selected: Selection?
            public let choices: [Choice]
        }

        public let id: UUID
        public let name: String
        public let symbol: String
        public let connection: Accessory.Connection
        public let isAvailable: Bool
        public let connectionTarget: Bool?
        public let summary: BatteryLevel.Part?
        public let batteries: [Battery]
        public let controls: [Control]

        public var battery: Battery? { batteries.first { $0.id == summary } }
        public var isConnected: Bool { isAvailable && connection == .connected }
        public var status: LocalizedStringResource {
            switch connection {
            case _ where !isAvailable: .init("Last seen", bundle: .module)
            case .connected: .init("Connected", bundle: .module)
            case .nearby: .init("Nearby", bundle: .module)
            case .away: .init("Out of range", bundle: .module)
            }
        }

        public var compactParts: [Battery] { [battery, batteries.first { $0.id == .chargingCase && $0.id != summary }].compactMap(\.self) }

        fileprivate func unavailable(showing batteries: [Battery]) -> Self {
            Self(id: id, name: name, symbol: symbol, connection: connection, isAvailable: false, connectionTarget: nil, summary: summary, batteries: batteries, controls: [])
        }
    }

    @MemberwiseInit(.public) public struct Track: Codable, Equatable, Sendable {
        public enum Skip: Int, CaseIterable, Codable, Sendable {
            case fifteen = 15
            case thirty = 30

            public var symbols: (back: String, forward: String) {
                switch self {
                case .fifteen: ("15.arrow.trianglehead.counterclockwise", "15.arrow.trianglehead.clockwise")
                case .thirty: ("30.arrow.trianglehead.counterclockwise", "30.arrow.trianglehead.clockwise")
                }
            }
        }

        public enum Position: Codable, Equatable, Sendable {
            case started(Date)
            case elapsed(TimeInterval)
        }

        @discardableResult public static func coverSize(observing size: CGSize? = nil) throws(FileError) -> CGFloat? {
            let group = try URL.applicationGroupIdentifier()
            let defaults = try FileError.require(UserDefaults(suiteName: group), or: .applicationGroupUnavailable(group))
            let key = "widgetArtworkSize"
            let previous = CGFloat(defaults.double(forKey: key))
            let side = size.map { min($0.width, $0.height) } ?? .zero
            switch side {
            case ...previous: return previous > 0 ? previous : nil
            case let larger:
                defaults.set(larger, forKey: key)
                return larger
            }
        }

        public let application: String
        public let identifier: String?
        public let title: String
        public let artist: String?
        public var artwork: Data?
        public let output: String?
        public let outputSymbol: String?
        public let duration: TimeInterval?
        public let position: Position?
        public let isPlaying: Bool
        public let skip: Skip
    }

    public let devices: [Device]
    public var track: Track?
    public var validity: DateInterval? = nil

    public func current(at date: Date) -> Self {
        switch validity {
        case let interval? where interval.start <= date && date < interval.end: self
        case nil, .some: retired
        }
    }

    private var batteryReadings: [Device] { devices.filter { $0.summary != nil }.map { device in device.unavailable(showing: device.batteries) } }

    public var retired: Self {
        let retained = devices.map { device in device.unavailable(showing: device.batteries.map { Device.Battery(id: $0.id, level: $0.level, tone: $0.tone, isCharging: nil, isStale: true) }) }
        return Self(devices: retained, track: nil)
    }

    public func changes(since previous: Self) -> [Kind] {
        let unchanged: [(kind: Kind, holds: Bool)] = [(.batteries, previous.batteryReadings == batteryReadings), (.device, previous.devices == devices), (.nowPlaying, previous.track == track)]
        let resumed = (previous.validity?.end ?? .distantPast) <= (validity?.start ?? .distantPast)
        return unchanged.filter { !$0.holds || resumed && validity != nil }.map(\.kind)
    }

    // --- [STORAGE]

    public static func location() throws(FileError) -> URL { try URL.applicationGroup().appending(component: "snapshot.json") }
    public static func read(at date: Date = .now) throws(FileError) -> Self? { try CodableFile<Self>(location()).read()?.current(at: date) }
}

extension BatteryLevel.Part {
    public var label: (title: LocalizedStringResource, symbol: String)? {
        switch self {
        case .single, .combined: nil
        case .left: (.init("Left", bundle: .module), "airpods.left")
        case .right: (.init("Right", bundle: .module), "airpods.right")
        case .chargingCase: (.init("Case", bundle: .module), "airpods.chargingcase")
        case .accessory(let name): (.init("\(name)", bundle: .module), "battery.100percent")
        case .position(let number), .service(.presentation(_, _, let number)): (.init("Battery \(number)", bundle: .module), "battery.100percent")
        case .service(.service): (.init("Battery", bundle: .module), "battery.100percent")
        }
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

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Device", bundle: .module))
    public static let defaultQuery = Query()

    public let id: UUID
    @Property(title: .init("Name", bundle: .module)) public var name: String
    @Property(title: .init("Connected", bundle: .module)) public var isConnected: Bool?
    @Property(title: .init("Battery Level", bundle: .module)) public var level: Double?
    private let status: LocalizedStringResource
    private let symbol: String

    public init(_ device: Snapshot.Device) {
        id = device.id
        status = device.status
        symbol = device.symbol
        name = device.name
        isConnected = device.isAvailable ? device.isConnected : nil
        level = device.battery.flatMap { $0.isStale ? nil : $0.level }
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: .init("\(name)", bundle: .module), subtitle: status, image: .init(systemName: symbol)) }
}
