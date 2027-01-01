private import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Configuration: FeatureReading {
        public let reading: Reading

        public var cookie: UInt16 { reading.word(0) }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { Self(reading: try await turn.query(reading.feature, 0)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func configuration(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Configuration {
        try await turn(until: deadline) { turn async throws(DeviceError) in HIDPP.Configuration(reading: try await turn.query(0x0020)) }
    }

    public func setConfigurationCookie(
        _ cookie: UInt16, expecting configuration: HIDPP.Configuration, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Configuration, UInt16> {
        try DeviceError.require(cookie != 0, .unsupportedReport)
        return try await connection.edit(cookie, of: target, expecting: configuration, until: deadline) { live, _ throws(DeviceError) in
            try live.difference(cookie, expecting: configuration) { $0.cookie }.map { [live.reading.feature.write(1, $0.bytesBE, fields: [.configurationCookie])] } ?? []
        }
    }
}
