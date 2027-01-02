internal import Algorithms
private import CasePathsCore
public import Encoding
public import Foundation
public import Host
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Configuration: FeatureReading {
        public let reading: Reading

        public var cookie: UInt16 { reading.word(0) }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { Self(reading: try await transaction.query(reading.feature, 0)) }
    }

    public struct Identity: Sendable {
        @MemberwiseInit(.public) public struct Transports: OptionSet, Hashable, Sendable {
            public static let bluetooth = Self(rawValue: 1 << 0)
            public static let bluetoothLowEnergy = Self(rawValue: 1 << 1)
            public static let eQuad = Self(rawValue: 1 << 2)
            public static let usb = Self(rawValue: 1 << 3)

            public let rawValue: UInt16
        }

        public struct Unit: Codable, Hashable, Sendable {
            public let vendorID: UInt32
            public let modelIDs: [UInt16]
            public let id: Data
        }

        public let reading: Reading
        public let serial: Result<Data, DeviceError>?

        public var serialNumber: Result<Data?, DeviceError>? { serial?.map { $0.isIdentifying ? $0 : nil } }
        public var entityCount: UInt8 { reading[0] }
        public var transports: Transports? { reading.feature.revision >= 1 ? Transports(rawValue: reading.word(5)) : nil }
        public var productIDs: [UInt16] { (0..<min(3, transports?.rawValue.nonzeroBitCount ?? 0)).map { offset in reading.word(7 + offset * 2) } }
        public var extensionByte: UInt8? { reading.feature.revision >= 2 ? reading[13] : nil }

        public var unit: Unit? {
            let (models, id) = (productIDs, reading.bytes(1..<5))
            return models.isEmpty || models.contains(0) || !id.isIdentifying ? nil : Unit(vendorID: HIDPP.vendorID, modelIDs: models, id: id)
        }
    }

    public struct Firmware: Sendable {
        public struct Revision: Hashable, Sendable, CustomStringConvertible {
            public let major: UInt8
            public let minor: UInt8
            public let build: UInt16

            public var description: String { "\(major).\(minor).\(build)" }
        }

        public enum Kind: UInt8, Sendable {
            case application
            case bootloader
            case hardware
            case touchpad
            case opticalSensor
            case softDevice
            case companion
            case factory
            case lightingEffect
            case motorDrive
        }

        public let reading: Reading
        public let index: UInt8

        public var type: OpenEnum<Kind> { OpenEnum(rawValue: reading[0]) }
        public var prefix: Data { reading.bytes(1..<4) }
        public var revision: Revision? { major.flatMap { major in minor.map { Revision(major: major, minor: $0, build: build) } } }
        public var rawVersion: UInt16 { reading.word(4) }
        public var rawBuild: UInt16 { reading.word(6) }
        public var isActive: Bool { reading[8] & 1 != 0 }
        public var transport: Data { reading.bytes(9..<Frame.long.capacity) }
        public var major: UInt8? { Self.decimal(reading[4]) }
        public var minor: UInt8? { Self.decimal(reading[5]) }
        public var version: UInt16? { Self.decimal(rawVersion) }
        public var build: UInt16 { Self.decimal(rawBuild) ?? rawBuild }

        private static func decimal<Value: FixedWidthInteger & UnsignedInteger>(_ value: Value) -> Value? {
            stride(from: Value.bitWidth - 4, through: 0, by: -4).reduce(Value?.some(0)) { result, shift in
                let digit = value >> shift & 0xF
                return digit < 10 ? result.map { $0 * 10 + digit } : nil
            }
        }
    }

    public struct Battery: Sendable {
        public enum Charge: UInt8, Sendable {
            case discharging
            case charging
            case nearlyFull
            case full
            case slowCharging
            case invalidBattery
            case thermalError
            case chargingError
        }

        public enum Power: UInt8, Sendable {
            case wired = 1
            case wireless
        }

        @MemberwiseInit(.public) public struct Level: OptionSet, Hashable, Sendable {
            public static let critical = Self(rawValue: 1 << 0)
            public static let low = Self(rawValue: 1 << 1)
            public static let good = Self(rawValue: 1 << 2)
            public static let full = Self(rawValue: 1 << 3)

            public let rawValue: UInt8
        }

        public struct Capabilities: Sendable {
            public let reading: Reading

            public var bands: UInt8 { reading[0] }
            public var flags: UInt8 { reading[1] }
            public var isRechargeable: Bool { flags & 1 != 0 }
            public var reportsPercentage: Bool { flags & 2 != 0 }
        }

        public struct Status: Sendable {
            let report: HIDReport
            let revision: UInt8
            let isGauged: Bool

            public var rawPercentage: UInt8 { report[Frame.headerLength] }
            public var percentage: UInt8? { isGauged && rawPercentage <= 100 ? rawPercentage : nil }
            public var level: Level { Level(rawValue: report[Frame.headerLength + 1]) }
            public var charge: OpenEnum<Charge> { OpenEnum(rawValue: report[Frame.headerLength + 2]) }
            public var externalPower: OpenEnum<Power>? { report[ifPresent: Frame.headerLength + 3].flatMap { source in source == 0 ? nil : OpenEnum(rawValue: source) } }
            public var fastCharging: UInt8? { revision >= 4 ? report[ifPresent: Frame.headerLength + 4] : nil }
            public var removable: UInt8? { revision >= 5 ? report[ifPresent: Frame.headerLength + 5] : nil }

            public func reading(for part: BatteryLevel.Part = .single) -> BatteryLevel? { percentage.flatMap { BatteryLevel(part: part, level: Double($0), isCharging: isCharging) } }

            public var isCharging: Bool? {
                switch charge.known {
                case .charging, .nearlyFull, .slowCharging: true
                case .discharging, .full: false
                case .invalidBattery, .thermalError, .chargingError, nil: nil
                }
            }
        }

        public let reading: Reading
        public let capabilities: Capabilities

        public var status: Status { Status(report: reading.report, revision: reading.feature.revision, isGauged: capabilities.reportsPercentage) }
    }

    public struct Names: HIDConnection.Observation {
        public enum Kind: UInt8, Sendable {
            case keyboard
            case remoteControl
            case numpad
            case mouse
            case trackpad
            case trackball
            case presenter
            case receiver
            case headset
            case webcam
            case steeringWheel
            case joystick
            case gamepad
            case dock
            case speaker
            case microphone
            case illuminationLight
            case programmableController
            case carSimPedals
            case adapter
        }

        public let target: HIDConnection.Target
        public let marketing: Result<String, DeviceError>
        public let type: Result<OpenEnum<Kind>, DeviceError>
        public let friendly: Result<String, DeviceError>
        public let defaultName: Result<String, DeviceError>
        public let marketingInfo: Reading?
        public let friendlyInfo: Reading?

        public var kind: Kind? { type.success?.known }
        public var category: DeviceModel.Category? {
            switch kind {
            case .keyboard, .numpad: .keyboard
            case .mouse, .trackball: .mouse
            case .trackpad: .trackpad
            case .headset: .headphones
            case .joystick, .gamepad, .steeringWheel, .programmableController, .carSimPedals: .controller
            case .speaker: .speaker
            case .remoteControl, .presenter, .receiver, .webcam, .dock, .microphone, .illuminationLight, .adapter, nil: nil
            }
        }
        public var maximum: UInt8? { friendlyInfo?[1] }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.names() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP {
    public static let configuration = Query<Configuration> { transaction async throws(DeviceError) in Configuration(reading: try await transaction.query(.configurationChange)) }

    public static let configurationCookie = Setting<Configuration, UInt16>(1, value: \.cookie, accepts: { _, cookie in cookie != 0 }, field: { _ in .configurationCookie })

    public static let identity = Query<Identity> { transaction async throws(DeviceError) in
        let feature = try await transaction.require(.deviceFirmwareVersion)
        let info = try await transaction.information(feature).reading
        let hasSerial = feature.revision >= 4 && info[14] & 1 != 0
        let serial = await transaction.outcome(when: hasSerial) { () async throws(DeviceError) in try await transaction.query(feature, 2, minimum: .long).bytes(0..<12) }
        try transaction.with { _ in () }
        return Identity(reading: info, serial: serial)
    }

    public static let firmware = Query<[Result<Firmware, DeviceError>]> { transaction async throws(DeviceError) in
        let info = try await transaction.capabilities(.deviceFirmwareVersion)
        return await transaction.rows(count: info[0]) { index async throws(DeviceError) in Firmware(reading: try await transaction.query(info.feature, 1, [index], minimum: .long), index: index) }
    }

    public static let unifiedBattery = Query<Battery> { transaction async throws(DeviceError) in
        let capabilities = Battery.Capabilities(reading: try await transaction.capabilities(.unifiedBattery))
        return Battery(reading: try await transaction.query(capabilities.reading.feature, 1), capabilities: capabilities)
    }

    public static let names = Query<Names> { transaction async throws(DeviceError) in try await transaction.names() }

    public static let friendlyName = Setting<Names, String?> { names, name throws(DeviceError) in
        try DeviceError.require(name.map { !$0.isEmpty && !$0.utf8.contains(0) } != false, .unsupportedReport)
        return { live, _ throws(DeviceError) in
            let current = try live.friendly.get()
            try DeviceError.require(try names.friendly.get() == current, .conflict)
            let feature = try DeviceError.require(live.friendlyInfo?.feature, or: .unsupportedReport)
            try DeviceError.require((name?.utf8.count ?? 0) <= Int(live.maximum ?? 0), .unsupportedReport)
            return switch name {
            case let name?: name == current ? [] : feature.chunks(of: name, function: 3, field: .name)
            case nil: try live.defaultName.get() == current ? [] : [feature.write(4, fields: [.name], storage: .persistent)]
            }
        }
    }
}

extension HIDPP.Feature {
    func chunks(of text: String, function: UInt8, prefix: [UInt8] = [], padding: Int = 0, field: HIDPP.Field) -> [HIDConnection.Step] {
        let size = HIDPP.Frame.long.capacity - prefix.count - 1
        return text.utf8.padded(to: padding).chunks(ofCount: size).map { bytes in write(function, prefix + [UInt8(bytes.startIndex)] + bytes.padded(to: size), fields: [field], storage: .persistent) }
    }
}

extension HIDConnection.Transaction {
    func unit(_ subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Identity.Unit? {
        do throws(DeviceError) {
            return switch try await lookup(HIDPP.Feature.ID.deviceFirmwareVersion.rawValue, on: subject) {
            case let feature? where feature.revision >= 1: try await information(feature).unit
            default: nil
            }
        } catch .conflict { throw retire(subject) }
    }

    fileprivate func information(_ feature: HIDPP.Feature) async throws(DeviceError) -> (reading: HIDPP.Reading, unit: HIDPP.Identity.Unit?) {
        let reading = try await query(feature, 0, minimum: feature.revision >= 1 ? .long : .short)
        let unit = HIDPP.Identity(reading: reading, serial: nil).unit
        let isSame = try directory(feature.target) { directory in
            directory.capabilities[feature.id] = reading
            directory.unit = directory.unit ?? unit
            return directory.unit == unit
        }
        try DeviceError.require(isSame, retire(feature.target))
        return (reading, unit)
    }

    func bytes(count: Int, chunk: (Data) async throws(DeviceError) -> Data) async throws(DeviceError) -> Data {
        var bytes = Data(capacity: count)
        while bytes.count < count, case let part = try await chunk(bytes), !part.isEmpty { bytes.append(part.prefix(count - bytes.count)) }
        return bytes
    }

    func text(length: UInt8, chunk: (UInt8) async throws(DeviceError) -> Data) async throws(DeviceError) -> String {
        let bytes = try await bytes(count: Int(length)) { read async throws(DeviceError) in try await chunk(UInt8(read.count)) }
        return try DeviceError.require(bytes.count == Int(length) ? String(data: bytes, encoding: .utf8) : nil, or: .malformed(bytes, offset: 0))
    }

    fileprivate func names() async throws(DeviceError) -> HIDPP.Names {
        func info(_ id: HIDPP.Feature.ID, _ function: UInt8) async -> Result<HIDPP.Reading, DeviceError> { await Result { () async throws(DeviceError) in try await query(id, function) } }
        func name(_ info: Result<HIDPP.Reading, DeviceError>, _ function: UInt8, lengthAt offset: Int = 0, echo: Int = 0) async -> Result<String, DeviceError> {
            await Result { () async throws(DeviceError) in
                let info = try info.get()
                return try await text(length: info[offset]) { start async throws(DeviceError) in try await query(info.feature, function, [start]).parameters.dropFirst(echo) }
            }
        }
        let marketingInfo = await info(.deviceName, 0)
        let marketing = await name(marketingInfo, 1)
        let type = await info(.deviceName, 2).map { OpenEnum<HIDPP.Names.Kind>(rawValue: $0[0]) }
        let friendlyInfo = await info(.deviceFriendlyName, 0)
        let friendly = await name(friendlyInfo, 1, echo: 1)
        let defaultName = await name(friendlyInfo, 2, lengthAt: 2, echo: 1)
        try with { _ in () }
        return HIDPP.Names(target: target, marketing: marketing, type: type, friendly: friendly, defaultName: defaultName, marketingInfo: marketingInfo.success, friendlyInfo: friendlyInfo.success)
    }
}
