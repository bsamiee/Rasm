private import AsyncAlgorithms
internal import CoreHID
private import Encoding
internal import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Version: Equatable, Sendable {
        public let address: UInt8
        public let protocolNumber: UInt8
        public let software: UInt8
        public let isLegacy: Bool
    }

    public struct Feature: Equatable, Sendable {
        public let target: HIDConnection.Target
        public let id: UInt16
        public let index: UInt8
        public let flags: UInt8
        public let version: UInt8?

        var revision: UInt8 { version ?? 0 }
        var isRegister: Bool { id == 0 && index != 0 }

        static func root(_ target: HIDConnection.Target) -> Self { Self(target: target, id: 0, index: 0, flags: 0, version: nil) }
        static func register(_ index: UInt8, on target: HIDConnection.Target) -> Self { Self(target: target, id: 0, index: index, flags: 0, version: nil) }

        func echo(of function: UInt8, _ arguments: some Collection<UInt8>) -> [UInt8?] {
            let leading: (skipped: Int, count: Int) =
                switch (id, function) {
                case (0, 1): (2, 3)
                case (0x1B04, 2...3), (0x1815, 3): (0, 2)
                case (0x2201, 1...2), (0x0007, 1...3), (0x1815, 1...2), (0x1815, 7): (0, 1)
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
                try confirm?(DeviceError.require(sent.report, or: .unanswered))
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
        var byID: [UInt16: Feature] = [:]
        var byIndex: [UInt8: Feature] = [:]
        var absent: Set<UInt16> = []
        var wheel = Wheel.Layout.vertical
        var thumbwheel: Thumbwheel?
        var battery: Battery.Capabilities?
        var controls: [UInt16: Control] = [:]
        var unit: Identity.Unit?
        var profileRevision = 0

        mutating func record(_ feature: Feature) throws(DeviceError) -> Feature {
            let sameID = byID[feature.id]
            let versionsAgree = sameID?.version == nil || feature.version == nil || sameID?.version == feature.version
            let matchesID = sameID.map { $0.index == feature.index && $0.flags == feature.flags } ?? true
            let matchesIndex = byIndex[feature.index].map { $0.id == feature.id } ?? true
            try DeviceError.require((feature.index == 0) == (feature.id == 0) && !absent.contains(feature.id) && versionsAgree && matchesID && matchesIndex, .conflict)
            let entry = feature.version == nil ? sameID ?? feature : feature
            (byID[entry.id], byIndex[entry.index]) = (entry, entry)
            return entry
        }

        func decode(_ report: HIDReport) -> Event.Kind? {
            let (feature, isLong) = (report[3] & 15 == 0 ? byIndex[report[2]] : nil, report.wireBytes.count == 20)
            let revision = feature?.revision ?? 0
            return switch (feature?.id ?? 0, report[3] >> 4) {
            case (0x1D4B, 0): .wireless(status: report[4], request: report[5], reason: report[6])
            case (0x1814, 0) where revision >= 2: .hostRequest(from: report[4], to: report[5])
            case (0x1004, 0): .battery(Battery.Status(report: report, revision: revision, isGauged: battery?.reportsPercentage == true))
            case (0x2121, 0): .wheel(Wheel.Movement(report: report, layout: wheel))
            case (0x2121, 1): .wheelSwitch(report[4] & 1)
            case (0x2150, 0) where isLong: .thumbwheel(Thumbwheel.Movement(report: report, flags: thumbwheel?.flags ?? 0, microsecondsPerTick: thumbwheel?.microsecondsPerTick ?? 0))
            case (0x1B04, 0) where isLong: .pressed(Control.pressed(in: report))
            case (0x1B04, 1) where isLong && revision >= 2: .xy(x: Int16(bitPattern: report.word(at: 4)), y: Int16(bitPattern: report.word(at: 6)))
            case (0x1B04, 2) where isLong: .analytics(Control.analytics(in: report))
            case (0x1B04, 4): .rawWheel(Wheel.Movement(report: report, layout: .vertical))
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DeviceError {
    var legacyRefusal: (address: UInt8, code: UInt8)? { if case .refused(let report) = stage, report.id?.rawValue == 0x10, report[2] == 0x8F { (report[1], report[5]) } else { nil } }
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
        let rows = await Array(
            (0..<count).async.map { index in
                await Result { () async throws(DeviceError) -> Value in
                    try self.with { _ in () }
                    return try await operation(index)
                }
            })
        return rows + repeatElement(.failure(DeviceError.cancelled), count: Int(count) - rows.count)
    }

    func outcome<Value: Sendable>(when isRequested: Bool, _ operation: () async throws(DeviceError) -> Value) async -> Result<Value, DeviceError>? {
        isRequested ? await Result(catching: operation) : nil
    }

    func directory<Value: Sendable>(_ subject: HIDConnection.Target, _ operation: (inout HIDPP.Directory) throws(DeviceError) -> Value) throws(DeviceError) -> Value {
        try session(HIDPP.Session.self) { session throws(DeviceError) in
            var table = try DeviceError.require(session.devices[subject], or: .staleTarget)
            defer { session.devices[subject] = table }
            return try operation(&table)
        }
    }

    func device(expecting pairing: HIDPP.Pairing? = nil) async throws(DeviceError) -> HIDPP.Device {
        let version = try await ping(target)
        let opened = Result { () throws(DeviceError) in
            try session(HIDPP.Session.self) { session throws(DeviceError) in
                switch pairing {
                case let pairing?: try session.open(target, expecting: pairing, version)
                case nil: try session.open(version, on: target.connectionID)
                }
            }
        }
        let subject = try opened.mapError { $0 == .conflict ? retire(target) : $0 }.get()
        let status = await Result { () async throws(DeviceError) -> HIDPP.Feature? in version.isLegacy ? nil : try await feature(0x1D4B, on: subject) }
        let isObserved = try observesLinks()
        let unit = await outcome(when: subject.position != nil && !version.isLegacy && !isObserved) { () async throws(DeviceError) in try await self.unit(subject) }
        try directory(subject) { _ in () }
        return HIDPP.Device(target: subject, version: version, wirelessStatus: status, pairingUnit: unit, connection: connection)
    }

    // --- [LOOKUPS]

    func feature(_ id: UInt16, on subject: HIDConnection.Target? = nil) async throws(DeviceError) -> HIDPP.Feature? {
        let subject = subject ?? target
        let table = try directory(subject) { $0 }
        try DeviceError.require(!table.version.isLegacy, .unsupportedRoute)
        return switch id {
        case 0: .root(subject)
        case _ where table.byID[id] != nil || table.absent.contains(id): table.byID[id]
        default: try await lookup(id, on: subject)
        }
    }

    func lookup(_ id: UInt16, on subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Feature? {
        let answer = try await query(.root(subject), 0, id.bytesBE)
        let entry = answer[0] == 0 ? nil : HIDPP.Feature(target: subject, id: id, index: answer[0], flags: answer[1], version: answer[2])
        return try directory(subject) { table throws(DeviceError) in
            try DeviceError.require(entry != nil || table.byID[id] == nil, .conflict)
            table.absent.formUnion(entry == nil ? [id] : [])
            return try entry.map { feature throws(DeviceError) in try table.record(feature) }
        }
    }

    func require(_ id: UInt16) async throws(DeviceError) -> HIDPP.Feature { try DeviceError.require(try await feature(id), or: .missingFeature(id)) }

    func ping(_ subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Version {
        do throws(DeviceError) {
            let reply = try await query(.root(subject), 1, [0, 0, .random(in: 1...255)])
            return HIDPP.Version(address: reply.report[1], protocolNumber: reply[0], software: reply[1], isLegacy: false)
        } catch {
            return switch error.legacyRefusal {
            case (let address, 1)?: HIDPP.Version(address: address, protocolNumber: 1, software: 0, isLegacy: true)
            case _: throw error.stage
            }
        }
    }

    // --- [REQUESTS]

    func query(_ id: UInt16, _ function: UInt8 = 0, isLong: Bool = false) async throws(DeviceError) -> HIDPP.Reading {
        try await query(require(id), function, isLong: isLong)
    }

    func settings(_ feature: HIDPP.Feature, isLong: Bool = false) async throws(DeviceError) -> (capabilities: HIDPP.Reading, reading: HIDPP.Reading) {
        let capabilities = try await query(feature, 0, isLong: isLong)
        return (capabilities, try await query(feature, 1))
    }

    func query(_ feature: HIDPP.Feature, _ function: UInt8, _ arguments: [UInt8] = [], isLong: Bool = false) async throws(DeviceError) -> HIDPP.Reading {
        let sent = try await issue(.init(feature: feature, function: function, arguments: arguments))
        let report = try DeviceError.require(sent.report, or: .unanswered)
        try DeviceError.require(!isLong || report.wireBytes.count == 20, .malformed(report.wireBytes, offset: report.wireBytes.count))
        return HIDPP.Reading(feature: feature, report: report, receivedAt: sent.event?.receivedAt ?? connection.watch.now())
    }

    func issue(
        _ command: HIDPP.Command, for purpose: HIDConnection.Purpose = .query, tag: UInt8 = 1
    ) async throws(DeviceError) -> (submission: HIDConnection.Submission, report: HIDReport?, event: HIDConnection.Event?) {
        let feature = command.feature
        let (request, reply) = try exchange(command, tag: tag)
        do throws(DeviceError) { return try await submit(request, to: feature.target, for: purpose, expecting: [purpose.operation == .send ? reply.observation : reply]) } catch .ambiguousReply {
            let used = request[3] & 15
            try DeviceError.require(!feature.isRegister && used < 15, .ambiguousReply)
            return try await issue(command, for: purpose, tag: used + 1)
        }
    }

    func exchange(_ command: HIDPP.Command, tag: UInt8 = 1) throws(DeviceError) -> (request: HIDReport, reply: HIDConnection.Expectation) {
        let feature = command.feature
        let (request, expected) = try session(HIDPP.Session.self, for: feature.target) { session throws(DeviceError) -> (HIDReport, HIDConnection.Expectation?) in
            let request = try session.request(command, tag: tag)
            return (request, try session.expectation(for: request, at: feature.target))
        }
        let origin = HIDConnection.Origin(connection, connection.descriptor)
        switch expected {
        case let reply? where !connection.watch.registry.state.withLock(\.replies).blocks([reply], from: origin): return (request, reply)
        case _ where tag < 15 && !feature.isRegister: return try exchange(command, tag: tag + 1)
        default: throw .ambiguousReply
        }
    }
}
