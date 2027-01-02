private import Algorithms
private import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Sensor: FeatureReading {
        public enum Layout: Sendable {
            case standard
            case sevenWords
        }

        public let reading: Reading
        public let supported: Reading
        public let layout: Layout
        public let resolutions: [UInt16]

        public var index: UInt8 { reading[0] }
        public var current: UInt16 { reading.word(1) }

        public var defaultDPI: UInt16? {
            let stored = reading.feature.revision >= 1 && reading.width == Frame.long.length ? reading.word(3) : 0
            return stored == 0 ? nil : stored
        }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.sensor(at: index, layout: layout) }

        fileprivate static func resolutions(_ reading: Reading, layout: Layout) throws(DeviceError) -> [UInt16] {
            let words = stride(from: 1, to: Frame.long.capacity - 1, by: 2).map { reading.word($0) }.prefix { $0 != 0 }
            try DeviceError.require(layout == .sevenWords || words.count <= 6, .unsupportedReport)
            let values = try words.indexed().map { index, word throws(DeviceError) -> StrideThrough<UInt16> in
                let (lower, upper) = (words[..<index].last, words[(index + 1)...].first)
                let isBounded = word > 0xE000 && (lower ?? .max) <= (upper ?? 0) && (upper ?? .max) < 0xE000
                try DeviceError.require(word < 0xE000 || isBounded, .malformed(reading.report.wireBytes, offset: Frame.headerLength + 1 + 2 * index))
                return word < 0xE000 ? stride(from: word, through: word, by: 1) : stride(from: lower ?? 0, through: upper ?? 0, by: Int(word & 0x1FFF))
            }
            try DeviceError.require(!words.isEmpty, .malformed(reading.report.wireBytes, offset: Frame.headerLength + 1))
            return Set(values.joined()).sorted()
        }
    }

    public struct ReportInterval: FeatureReading {
        public let reading: Reading
        public let capabilities: Reading

        public var active: UInt8 { reading[0] }
        public var supported: [UInt8] { (1...8).filter { interval in capabilities[0] & (1 << (interval - 1)) != 0 } }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.reportInterval() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP {
    public static let sensorCount = Query<UInt8> { transaction async throws(DeviceError) in try await transaction.query(.adjustableDPI)[0] }

    public static func sensor(at index: UInt8, layout: Sensor.Layout = .standard) -> Query<Sensor> {
        Query { transaction async throws(DeviceError) in try await transaction.sensor(at: index, layout: layout) }
    }

    public static let dpi = Setting<Sensor, UInt16>(3, value: \.current, accepts: { sensor, dpi in sensor.resolutions.contains(dpi) }, index: { [$0.index] }, field: { .sensitivity($0.index) })

    public static let reportInterval = Query<ReportInterval> { transaction async throws(DeviceError) in try await transaction.reportInterval() }

    public static let reportRate = Setting<ReportInterval, UInt8> { value, interval throws(DeviceError) in
        try DeviceError.require(value.supported.contains(interval), .unsupportedReport)
        return { live, transaction async throws(DeviceError) in
            let changed = try live.difference(interval, expecting: value) { $0.active }
            try DeviceError.require(live.supported.contains(interval), .unsupportedReport)
            let onboard = changed == nil ? nil : try await transaction.feature(HIDPP.Feature.ID.onboardProfiles.rawValue)
            let mode = onboard == nil ? nil : try await transaction.query(.onboardProfiles, 2)[0]
            try DeviceError.require(mode == nil || mode == Onboard.Mode.host.rawValue, .unsupportedRoute)
            return changed.map { [live.reading.feature.write(2, [$0], fields: [.reportInterval])] } ?? []
        }
    }
}

extension HIDConnection.Transaction {
    fileprivate func sensor(at index: UInt8, layout: HIDPP.Sensor.Layout) async throws(DeviceError) -> HIDPP.Sensor {
        let feature = try await require(.adjustableDPI)
        try DeviceError.require(try await query(feature, 0)[0] > index, .unsupportedRoute)
        let supported = try await query(feature, 1, [index], minimum: .long)
        let resolutions = try HIDPP.Sensor.resolutions(supported, layout: layout)
        return HIDPP.Sensor(reading: try await query(feature, 2, [index]), supported: supported, layout: layout, resolutions: resolutions)
    }

    fileprivate func reportInterval() async throws(DeviceError) -> HIDPP.ReportInterval {
        let (capabilities, reading) = try await settings(require(.reportRate))
        return HIDPP.ReportInterval(reading: reading, capabilities: capabilities)
    }
}
