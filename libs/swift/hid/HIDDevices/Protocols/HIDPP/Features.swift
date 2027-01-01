private import AsyncAlgorithms
internal import CoreHID
private import Encoding
internal import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Version: Equatable, Sendable {
        enum PingRefusal: UInt8 {
            case invalidCommand = 1
            case unknownDevice = 8
            case resourceError = 9
        }

        public let address: UInt8
        public let protocolNumber: UInt8
        public let software: UInt8
        public let isLegacy: Bool
    }

    public struct Feature: Equatable, Sendable {
        fileprivate static let wirelessStatusID: UInt16 = 0x1D4B

        public let target: HIDConnection.Target
        public let id: UInt16
        public let index: UInt8
        public let flags: UInt8
        public let version: UInt8?

        var revision: UInt8 { version ?? 0 }
        var isRegister: Bool { id == 0 && index != 0 }

        static func root(_ target: HIDConnection.Target) -> Self { register(0, on: target) }
        static func register(_ index: UInt8, on target: HIDConnection.Target) -> Self { Self(target: target, id: 0, index: index, flags: 0, version: nil) }

        func echo(of function: UInt8, _ arguments: some Collection<UInt8>) -> [UInt8?] {
            let leading: (skipped: Int, count: Int) =
                switch (id, function) {
                case (0, 1): (2, 3)
                case (Control.featureID, 2...3), (Hosts.Information.featureID, 3): (0, 2)
                case (0x2201, 1...2), (Names.friendlyFeatureID, 1...3), (Hosts.Information.featureID, 1...2), (Hosts.Information.featureID, 7): (0, 1)
                case (0x2201, 3) where revision >= 1: (0, 3)
                default: (0, 0)
                }
            return arguments.prefix(leading.count).enumerated().map { offset, byte in offset < leading.skipped ? nil : byte }
        }

        func write(
            _ function: UInt8, _ arguments: [UInt8] = [], fields: [Field], storage: HIDConnection.Write.Storage? = nil, claim: UUID? = nil,
            confirming confirm: (@Sendable (HIDReport) throws(DeviceError) -> Void)? = nil
        ) -> HIDConnection.Step {
            HIDConnection.Step { turn async throws(DeviceError) in
                let command = Command(feature: self, function: function, arguments: arguments)
                let sent = try await turn.issue(command, for: .init(operation: .edit, fields: fields, storage: storage, claim: claim))
                let report = try DeviceError.require(sent.report, or: .unanswered)
                try confirm?(report)
            }
        }
    }

    struct Command: Sendable {
        let feature: Feature
        let function: UInt8
        var arguments: [UInt8] = []
    }

    struct Directory: Sendable {
        let version: Version
        var indices: [UInt16: UInt8] = [:]
        private(set) var byIndex: [UInt8: Feature] = [:]
        var wheel = Wheel.Layout.vertical
        var thumbwheel: Thumbwheel?
        var capabilities: [UInt16: Reading] = [:]
        var controls: [UInt16: Control] = [:]
        var unit: Identity.Unit?
        var profileRevision = 0

        mutating func record(_ feature: Feature) throws(DeviceError) -> Feature {
            let known = byIndex[feature.index] ?? feature
            let compatible = known.version == nil || feature.version == nil || known.version == feature.version
            let same = known.id == feature.id && known.flags == feature.flags && (indices[feature.id] ?? feature.index) == feature.index
            try DeviceError.require(feature.id != 0 && feature.index != 0 && compatible && same, .conflict)
            let entry = feature.version == nil ? known : feature
            (indices[entry.id], byIndex[entry.index]) = (entry.index, entry)
            return entry
        }

        func decode(_ report: HIDReport) -> Event.Kind? {
            let feature = byIndex[report[2]]
            let revision = feature?.revision ?? 0
            return switch (feature?.id ?? 0, report[3] >> 4) {
            case (Feature.wirelessStatusID, 0): .wireless(status: report[4], request: report[5], reason: report[6])
            case (Hosts.featureID, 0) where revision >= 2: .hostRequest(from: report[4], to: report[5])
            case (Battery.featureID, 0): .battery(.init(report: report, revision: revision, isGauged: capabilities[Battery.featureID].map(Battery.Capabilities.init)?.reportsPercentage == true))
            case (HIDPP.Haptics.featureID, 0): .hapticStatus(.init(report: report))
            case (Wheel.featureID, 0): .wheel(Wheel.Movement(report: report, layout: wheel))
            case (Wheel.featureID, 1): .wheelSwitch(report[4] & 1)
            case (Thumbwheel.featureID, 0): .thumbwheel(Thumbwheel.Movement(report: report, flags: thumbwheel?.flags ?? 0, microsecondsPerTick: thumbwheel?.microsecondsPerTick ?? 0))
            case (Control.featureID, 0): .pressed(Control.pressed(in: report))
            case (Control.featureID, 1) where revision >= 2: .xy(x: Int16(bitPattern: report.word(at: 4)), y: Int16(bitPattern: report.word(at: 6)))
            case (Control.featureID, 2): .analytics(Control.analytics(in: report))
            case (Control.featureID, 4): .rawWheel(Wheel.Movement(report: report, layout: .vertical))
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DeviceError {
    var pingRefusal: (address: UInt8, code: HIDPP.Version.PingRefusal)? {
        if case .refused(let report) = stage, report.id?.rawValue == HIDPP.Frame.short.rawValue, report.wireBytes.count == HIDPP.Frame.short.length, report[2] == 0x8F {
            HIDPP.Version.PingRefusal(rawValue: report[5]).map { (report[1], $0) }
        } else {
            nil
        }
    }
}

extension HIDPP.Device {
    public func feature(_ id: UInt16, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Feature? {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.feature(id) }
    }

    public func features(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> [Result<HIDPP.Feature, DeviceError>] {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            let directory = try await turn.require(0x0001)
            return try await turn.rows(count: turn.query(directory, 0)[0]) { offset async throws(DeviceError) in
                let reply = try await turn.query(directory, 1, [offset + 1])
                let feature = HIDPP.Feature(target: self.target, id: reply.word(0), index: offset + 1, flags: reply[2], version: directory.revision > 0 ? reply[ifPresent: 3] : nil)
                return try turn.directory(self.target) { table throws(DeviceError) in try table.record(feature) }
            }
        }
    }
}

extension HIDConnection.Turn {
    func rows<Value: Sendable>(count: UInt8, _ operation: @escaping @Sendable (UInt8) async throws(DeviceError) -> Value) async -> [Result<Value, DeviceError>] {
        let rows = await Array((0..<count).async.map { index in await Result { () async throws(DeviceError) in try await operation(index) } })
        return rows + repeatElement(.failure(DeviceError.cancelled), count: Int(count) - rows.count)
    }

    func outcome<Value: Sendable>(when isRequested: Bool, _ operation: () async throws(DeviceError) -> Value) async -> Result<Value, DeviceError>? {
        isRequested ? await Result(catching: operation) : nil
    }

    func directory<Value: Sendable>(_ subject: HIDConnection.Target, _ operation: (inout HIDPP.Directory) throws(DeviceError) -> Value) throws(DeviceError) -> Value {
        try session(HIDPP.Session.self, for: subject) { session throws(DeviceError) in
            let index = try DeviceError.require(session.devices.index(forKey: subject), or: .staleTarget)
            return try operation(&session.devices.values[index])
        }
    }

    func device(expecting pairing: HIDPP.Pairing? = nil) async throws(DeviceError) -> HIDPP.Device {
        do throws(DeviceError) {
            let version = try await ping(target)
            let subject = try session(HIDPP.Session.self) { session throws(DeviceError) in
                switch pairing {
                case let pairing?: try session.open(target, expecting: pairing, version)
                case nil: try session.open(version, on: target.connectionID)
                }
            }
            let status = await Result { () async throws(DeviceError) -> HIDPP.Feature? in version.isLegacy ? nil : try await feature(HIDPP.Feature.wirelessStatusID, on: subject) }
            let needsUnit = try subject.position != nil && !version.isLegacy ? !observesLinks() : false
            let unit = await outcome(when: needsUnit) { () async throws(DeviceError) in try await self.unit(subject) }
            try with(on: subject) { _ in () }
            return HIDPP.Device(target: subject, version: version, wirelessStatus: status, pairingUnit: unit, connection: connection)
        } catch .conflict { throw retire(target) }
    }

    // --- [LOOKUPS]

    func feature(_ id: UInt16, on subject: HIDConnection.Target? = nil) async throws(DeviceError) -> HIDPP.Feature? {
        let subject = subject ?? target
        let table = try session(HIDPP.Session.self, for: subject) { session throws(DeviceError) in try DeviceError.require(session.devices[subject], or: .staleTarget) }
        try DeviceError.require(!table.version.isLegacy, .unsupportedRoute)
        return switch (id, table.indices[id]) {
        case (0, _): .root(subject)
        case (_, 0?): nil
        case (_, let index?) where table.byIndex[index]?.version != nil: table.byIndex[index]
        default: try await lookup(id, on: subject)
        }
    }

    func lookup(_ id: UInt16, on subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Feature? {
        let answer = try await query(.root(subject), 0, id.bytesBE)
        return try directory(subject) { table throws(DeviceError) in
            switch answer[0] {
            case 0:
                try DeviceError.require(table.indices[id, default: 0] == 0, .conflict)
                table.indices[id] = 0
                return nil
            case let index: return try table.record(.init(target: subject, id: id, index: index, flags: answer[1], version: answer[2]))
            }
        }
    }

    func require(_ id: UInt16) async throws(DeviceError) -> HIDPP.Feature { try DeviceError.require(try await feature(id), or: .missingFeature(id)) }

    func ping(_ subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Version {
        do throws(DeviceError) {
            let reply = try await query(.root(subject), 1, [0, 0, .random(in: 1...UInt8.max)])
            return HIDPP.Version(address: reply.report[1], protocolNumber: reply[0], software: reply[1], isLegacy: false)
        } catch {
            return switch error.pingRefusal {
            case (let address, .invalidCommand)?: HIDPP.Version(address: address, protocolNumber: 1, software: 0, isLegacy: true)
            case (let address, .unknownDevice)? where address == target.position: throw retire(subject, with: error.stage)
            case _: throw error.stage
            }
        }
    }

    // --- [REQUESTS]

    func query(_ id: UInt16, _ function: UInt8 = 0, minimum: HIDPP.Frame = .short) async throws(DeviceError) -> HIDPP.Reading { try await query(require(id), function, minimum: minimum) }

    func capabilities(_ id: UInt16, caching minimum: HIDPP.Frame = .short) async throws(DeviceError) -> HIDPP.Reading {
        switch try session(HIDPP.Session.self, { $0.devices[target]?.capabilities[id] }) {
        case let reading? where reading.width >= minimum.length: return reading
        default:
            let reading = try await query(id)
            try directory(target) { $0.capabilities[id] = reading }
            return reading
        }
    }

    func settings(_ feature: HIDPP.Feature, minimum: HIDPP.Frame = .short) async throws(DeviceError) -> (capabilities: HIDPP.Reading, reading: HIDPP.Reading) {
        let capabilities = try await query(feature, 0, minimum: minimum)
        return (capabilities, try await query(feature, 1))
    }

    func query(_ feature: HIDPP.Feature, _ function: UInt8, _ arguments: [UInt8] = [], minimum: HIDPP.Frame = .short) async throws(DeviceError) -> HIDPP.Reading {
        let sent = try await issue(.init(feature: feature, function: function, arguments: arguments))
        let report = try DeviceError.require(sent.report, or: .unanswered)
        try DeviceError.require(report.wireBytes.count >= minimum.length, .malformed(report.wireBytes, offset: report.wireBytes.count))
        return HIDPP.Reading(feature: feature, report: report, receivedAt: sent.event?.receivedAt ?? connection.watch.now())
    }

    func issue(
        _ command: HIDPP.Command, for purpose: HIDConnection.Purpose = .query, tag: UInt8 = 1
    ) async throws(DeviceError) -> (submission: HIDConnection.Submission, report: HIDReport?, event: HIDConnection.Event?) {
        let (request, reply, selected) = try exchange(command, tag: tag)
        do throws(DeviceError) { return try await submit(request, to: command.feature.target, for: purpose, expecting: [purpose.operation == .send ? reply.observation : reply]) } catch .ambiguousReply
        { return try await issue(command, for: purpose, tag: selected + 1) }
    }

    func exchange(_ command: HIDPP.Command, tag: UInt8 = 1) throws(DeviceError) -> (request: HIDReport, reply: HIDConnection.Expectation, tag: UInt8) {
        let subject = command.feature.target
        let route = try session(HIDPP.Session.self, for: subject) { $0 }
        let pending = connection.watch.registry.state.withLock(\.replies)
        let origin = HIDConnection.Origin(connection, connection.descriptor)
        func select(_ tag: UInt8) throws(DeviceError) -> (HIDReport, HIDConnection.Expectation, UInt8) {
            try DeviceError.require(tag <= (command.feature.isRegister ? 1 : 0x0F), .ambiguousReply)
            let request = try route.request(command, tag: tag)
            return switch try route.expectation(for: request, at: subject) {
            case let reply? where !pending.blocks(reply, from: origin): (request, reply, tag)
            default: try select(tag + 1)
            }
        }
        return try select(tag)
    }
}
