internal import Algorithms
internal import Concurrency
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Identity: Sendable {
        public struct Unit: Hashable, Sendable {
            public let vendorID: UInt32
            public let modelIDs: [UInt16]
            public let id: Data
        }

        public let reading: Reading
        public let serial: Result<Data, DeviceError>?

        public var entityCount: UInt8 { reading[0] }
        public var transportMask: UInt16? { reading.feature.revision >= 1 ? reading.word(5) : nil }
        public var productIDs: [UInt16] { (0..<min(3, transportMask?.nonzeroBitCount ?? 0)).map { offset in reading.word(7 + offset * 2) } }
        public var extensionByte: UInt8? { reading.feature.revision >= 2 ? reading[13] : nil }
        public var unit: Unit? {
            let (models, id) = (productIDs, reading.bytes(1..<5))
            return models.isEmpty || models.contains(0) || !id.isIdentifying ? nil : Unit(vendorID: 0x046D, modelIDs: models, id: id)
        }
    }

    public struct Firmware: Sendable {
        public let reading: Reading
        public let index: UInt8

        public var type: UInt8 { reading[0] }
        public var prefix: Data { reading.bytes(1..<4) }
        public var rawVersion: UInt16 { reading.word(4) }
        public var rawBuild: UInt16 { reading.word(6) }
        public var active: Bool { reading[8] & 1 != 0 }
        public var transport: Data { reading.bytes(9..<16) }
        public var version: UInt16? { Self.decimal(rawVersion) }
        public var build: UInt16 { Self.decimal(rawBuild) ?? rawBuild }

        private static func decimal(_ value: UInt16) -> UInt16? { UInt16(String(value, radix: 16)) }
    }

    public struct Names: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let marketing: Result<String, DeviceError>
        public let type: Result<UInt8, DeviceError>
        public let friendly: Result<String, DeviceError>
        public let defaultName: Result<String, DeviceError>
        public let marketingInfo: Reading?
        public let friendlyInfo: Reading?
        public var maximum: UInt8? { friendlyInfo?[1] }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.names() }
    }

    public struct Battery: Sendable {
        public struct Capabilities: Sendable {
            public let reading: Reading
            public var bands: UInt8 { reading[0] }
            public var flags: UInt8 { reading[1] }
            public var rechargeable: Bool { flags & 1 != 0 }
            public var reportsPercentage: Bool { flags & 2 != 0 }
        }

        public struct Status: Sendable {
            let report: HIDReport
            let revision: UInt8
            let isGauged: Bool

            public var rawPercentage: UInt8 { report[4] }
            public var percentage: UInt8? { isGauged && rawPercentage <= 100 ? rawPercentage : nil }
            public var level: UInt8 { report[5] }
            public var chargingStatus: UInt8 { report[6] }
            public var externalPower: UInt8? { report[ifPresent: 7] }
            public var fastCharging: UInt8? { revision >= 4 ? report[ifPresent: 8] : nil }
            public var removable: UInt8? { revision >= 5 ? report[ifPresent: 9] : nil }
        }

        public let reading: Reading
        public let capabilities: Capabilities
        public var status: Status { Status(report: reading.report, revision: reading.feature.revision, isGauged: capabilities.reportsPercentage) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func identity(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Identity {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            let feature = try await turn.require(3)
            let info = try await turn.query(feature, 0, isLong: feature.revision >= 1)
            let hasSerial = feature.revision >= 4 && info[14] & 1 != 0
            let serial = await turn.outcome(when: hasSerial) { () async throws(DeviceError) in try await turn.query(feature, 2, isLong: true).bytes(0..<12) }
            let identity = HIDPP.Identity(reading: info, serial: serial)
            try turn.remember(identity)
            return identity
        }
    }

    public func firmware(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> [Result<HIDPP.Firmware, DeviceError>] {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            let feature = try await turn.require(3)
            return try await turn.rows(count: turn.query(feature, 0)[0]) { index async throws(DeviceError) in
                HIDPP.Firmware(reading: try await turn.query(feature, 1, [index], isLong: true), index: index)
            }
        }
    }

    public func battery(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Battery {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            let capabilities = HIDPP.Battery.Capabilities(reading: try await turn.query(turn.require(0x1004), 0))
            try turn.directory(target) { $0.battery = capabilities }
            return HIDPP.Battery(reading: try await turn.query(capabilities.reading.feature, 1), capabilities: capabilities)
        }
    }

    // --- [NAMES]

    public func names(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Names {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.names() }
    }

    public func setFriendlyName(_ name: String, expecting names: HIDPP.Names, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Names, String?> {
        try DeviceError.require(!name.isEmpty && !name.utf8.contains(0), .unsupportedReport)
        return try await rename(name, expecting: names, until: deadline)
    }

    public func resetFriendlyName(expecting names: HIDPP.Names, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Names, String?> {
        try await rename(nil, expecting: names, until: deadline)
    }

    private func rename(_ name: String?, expecting names: HIDPP.Names, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Names, String?> {
        try await connection.edit(name, of: target, expecting: names, until: deadline) { live, _ throws(DeviceError) in
            let feature = try DeviceError.require(live.friendlyInfo?.feature, or: .unsupportedReport)
            try DeviceError.require((name?.utf8.count ?? 0) <= Int(live.maximum ?? 0), .unsupportedReport)
            let isChanged = try live.difference(name == nil ? live.defaultName.get() : name, expecting: names) { try? $0.friendly.get() } != nil
            let writes = name.map { feature.chunks(of: $0, function: 3, size: 15, field: .name) } ?? [feature.write(4, fields: [.name], storage: .persistent)]
            return isChanged ? writes : []
        }
    }
}

extension HIDPP.Feature {
    func chunks(of text: String, function: UInt8, prefix: [UInt8] = [], size: Int, padding: Int = 0, field: HIDPP.Field) -> [HIDConnection.Step] {
        text.utf8.padded(to: padding).chunks(ofCount: size).enumerated().map { index, bytes in
            write(function, prefix + [UInt8(index * size)] + bytes.padded(to: size), fields: [field], storage: .persistent)
        }
    }
}

extension HIDConnection.Turn {
    func unit(_ subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Identity.Unit? {
        do throws(DeviceError) {
            switch try await lookup(3, on: subject) {
            case let feature? where feature.revision >= 1:
                let identity = HIDPP.Identity(reading: try await query(feature, 0, isLong: true), serial: nil)
                try remember(identity)
                return identity.unit
            default: return nil
            }
        } catch .conflict { throw retire(subject) }
    }

    fileprivate func remember(_ identity: HIDPP.Identity) throws(DeviceError) {
        let isSame = try directory(identity.reading.target) { directory in
            defer { directory.unit = directory.unit ?? identity.unit }
            return directory.unit == nil || directory.unit == identity.unit
        }
        try DeviceError.require(isSame, retire(identity.reading.target))
    }

    func bytes(count: Int, chunk: (Data) async throws(DeviceError) -> Data) async throws(DeviceError) -> Data {
        var bytes = Data()
        while bytes.count < count, case let part = try await chunk(bytes), !part.isEmpty { bytes.append(part.prefix(count - bytes.count)) }
        return bytes
    }

    func text(length: UInt8, chunk: (UInt8) async throws(DeviceError) -> Data) async throws(DeviceError) -> String {
        let bytes = try await bytes(count: Int(length)) { read async throws(DeviceError) in try await chunk(UInt8(read.count)) }
        return try DeviceError.require(bytes.count == Int(length) ? String(data: bytes, encoding: .utf8) : nil, or: .malformed(bytes, offset: 0))
    }

    fileprivate func names() async throws(DeviceError) -> HIDPP.Names {
        func info(_ id: UInt16, _ function: UInt8) async -> Result<HIDPP.Reading, DeviceError> {
            await Result { () async throws(DeviceError) in try await query(require(id), function) }
        }
        func name(_ info: Result<HIDPP.Reading, DeviceError>, _ function: UInt8, lengthAt offset: Int = 0, echo: Int = 0) async -> Result<String, DeviceError> {
            await Result { () async throws(DeviceError) in
                let info = try info.get()
                return try await text(length: info[offset]) { start async throws(DeviceError) in try await query(info.feature, function, [start]).parameters.dropFirst(echo) }
            }
        }
        let marketingInfo = await info(5, 0)
        let marketing = await name(marketingInfo, 1)
        let type = await info(5, 2).map { $0[0] }
        let friendlyInfo = await info(7, 0)
        let friendly = await name(friendlyInfo, 1, echo: 1)
        let defaultName = await name(friendlyInfo, 2, lengthAt: 2, echo: 1)
        try with { _ in () }
        return HIDPP.Names(
            target: target, marketing: marketing, type: type, friendly: friendly, defaultName: defaultName, marketingInfo: try? marketingInfo.get(), friendlyInfo: try? friendlyInfo.get())
    }
}
