private import AsyncAlgorithms
private import CasePathsCore
private import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
private import MemberwiseInit
private import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Query<Value: Sendable>: Sendable { let perform: @Sendable (HIDConnection.Transaction) async throws(DeviceError) -> Value }

    public struct Setting<Value: Sendable, Change: Sendable>: Sendable {
        fileprivate let apply: @Sendable (Device, Change, Value, ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Value, Change>

        init(_ prepare: @escaping @Sendable (Value, Change) throws(DeviceError) -> @Sendable (Value, HIDConnection.Transaction) async throws(DeviceError) -> [HIDConnection.Step])
        where Value: HIDConnection.Observation {
            apply = { device, change, prior, deadline async throws(DeviceError) in
                try await device.connection.edit(change, of: device.target, expecting: prior, until: deadline, planning: prepare(prior, change))
            }
        }
    }

    public struct Version: Equatable, Sendable {
        enum ErrorCode: UInt8 {
            case invalidCommand = 1
            case unknownDevice = 8
            case resourceError = 9
        }

        public let address: UInt8
        public let protocolNumber: UInt8
        public let software: UInt8
        public let isLegacy: Bool

        var supportsFeatures: Bool { !isLegacy && protocolNumber >= 2 }
    }

    public struct Feature: Equatable, Sendable {
        enum ID: UInt16 {
            case root = 0
            case featureSet = 0x0001
            case deviceFirmwareVersion = 0x0003
            case deviceName = 0x0005
            case deviceFriendlyName = 0x0007
            case configurationChange = 0x0020
            case unifiedBattery = 0x1004
            case changeHost = 0x1814
            case hostsInfo = 0x1815
            case haptic = 0x19B0
            case forceSensingButton = 0x19C0
            case reprogrammableControls = 0x1B04
            case wirelessDeviceStatus = 0x1D4B
            case smartShift = 0x2110
            case smartShiftEnhanced = 0x2111
            case hiResWheel = 0x2121
            case thumbWheel = 0x2150
            case adjustableDPI = 0x2201
            case reportRate = 0x8060
            case onboardProfiles = 0x8100
        }

        @MemberwiseInit(.public) public struct Flags: OptionSet, Hashable, Sendable {
            public static let complianceDeactivatable = Self(rawValue: 1 << 3)
            public static let manufacturingDeactivatable = Self(rawValue: 1 << 4)
            public static let engineering = Self(rawValue: 1 << 5)
            public static let hidden = Self(rawValue: 1 << 6)
            public static let obsolete = Self(rawValue: 1 << 7)

            public let rawValue: UInt8
        }

        public let target: HIDConnection.Target
        public let id: UInt16
        public let index: UInt8
        public let flags: Flags
        public let version: UInt8?

        var revision: UInt8 { version ?? 0 }
        var isRegister: Bool { id == 0 && index != 0 }

        static func root(_ target: HIDConnection.Target) -> Self { register(0, on: target) }
        static func register(_ index: UInt8, on target: HIDConnection.Target) -> Self { Self(target: target, id: 0, index: index, flags: [], version: nil) }

        func echo(of function: UInt8, _ arguments: some Collection<UInt8>) -> [UInt8?] {
            let leading: (skipped: Int, count: Int) =
                switch (ID(rawValue: id), function) {
                case (.root, 1): (2, 3)
                case (.reprogrammableControls, 2...3), (.hostsInfo, 3): (0, 2)
                case (.adjustableDPI, 1...2), (.deviceFriendlyName, 1...3), (.hostsInfo, 1...2), (.hostsInfo, 7): (0, 1)
                case (.adjustableDPI, 3) where revision >= 1: (0, 3)
                default: (0, 0)
                }
            return arguments.prefix(leading.count).enumerated().map { offset, byte in offset < leading.skipped ? nil : byte }
        }

        func write(
            _ function: UInt8, _ arguments: [UInt8] = [], fields: [Field], storage: HIDConnection.Write.Storage? = nil, claim: UUID? = nil,
            confirming confirm: (@Sendable (HIDReport) throws(DeviceError) -> Void)? = nil
        ) -> HIDConnection.Step {
            HIDConnection.Step { transaction async throws(DeviceError) in
                let command = Command(feature: self, function: function, arguments: arguments)
                let sent = try await transaction.issue(command, for: .init(operation: .edit, fields: fields, storage: storage, claim: claim))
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
        var controls: [Control.ID: Control] = [:]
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

        func notification(_ report: HIDReport, on target: HIDConnection.Target, channel: UInt16) -> HIDConnection.Classification? {
            let (index, function) = (report[2], report[3])
            let feature = byIndex[index]
            let revision = feature?.revision ?? 0
            let kind: Event.Kind?
            switch (feature.flatMap { Feature.ID(rawValue: $0.id) }, function >> 4) {
            case _ where !version.supportsFeatures || function & Frame.softwareMask != 0: return nil
            case _ where index == 0 || index == Frame.registerError || index == Frame.featureError || feature == nil && index >= 0x40: return nil
            case (.reprogrammableControls, 0...2) where report.wireBytes.count != Frame.long.length, (.thumbWheel, 0) where report.wireBytes.count != Frame.long.length: return nil
            case (.wirelessDeviceStatus, 0): kind = .wireless(status: report[4], request: report[5], reason: report[6])
            case (.changeHost, 0) where revision >= 2: kind = .hostRequest(from: report[4], to: report[5])
            case (.unifiedBattery, 0):
                let battery = feature.flatMap { capabilities[$0.id] }.map(Battery.Capabilities.init)
                kind = .battery(.init(report: report, revision: revision, isGauged: battery?.reportsPercentage == true))
            case (.haptic, 0): kind = .hapticStatus(.init(report: report))
            case (.hiResWheel, 0): kind = .wheel(Wheel.Movement(report: report, layout: wheel))
            case (.hiResWheel, 1): kind = .wheelSwitch(report[4] & 1)
            case (.thumbWheel, 0): kind = .thumbwheel(Thumbwheel.Movement(report: report, flags: thumbwheel?.flags ?? 0, microsecondsPerTick: thumbwheel?.microsecondsPerTick ?? 0))
            case (.reprogrammableControls, 0): kind = .pressed(Control.pressed(in: report))
            case (.reprogrammableControls, 1) where revision >= 2: kind = .xy(x: Int16(bitPattern: report.word(at: 4)), y: Int16(bitPattern: report.word(at: 6)))
            case (.reprogrammableControls, 2): kind = .analytics(Control.analytics(in: report))
            case (.reprogrammableControls, 4): kind = .rawWheel(Wheel.Movement(report: report, layout: .vertical))
            default: kind = nil
            }
            return .init(target: target, notification: kind.map { Event(target: target, address: report[1], kind: $0) }, channel: channel)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DeviceError {
    var pingError: (address: UInt8, code: HIDPP.Version.ErrorCode)? {
        stage[case: \.refused].flatMap { report in
            let isShort = report.id == HIDPP.Frame.short.id && report.wireBytes.count == HIDPP.Frame.short.length
            return isShort && report[2] == HIDPP.Frame.registerError ? HIDPP.Version.ErrorCode(rawValue: report[5]).map { (report[1], $0) } : nil
        }
    }
}

extension HIDPP.Setting where Value: HIDPP.FeatureReading, Change == UInt16 {
    init(
        _ function: UInt8, value: @escaping @Sendable (Value) -> UInt16, accepts: @escaping @Sendable (Value, UInt16) -> Bool, index: @escaping @Sendable (Value) -> [UInt8] = { _ in [] },
        field: @escaping @Sendable (Value) -> HIDPP.Field
    ) {
        self.init { prior, requested throws(DeviceError) in
            try DeviceError.require(accepts(prior, requested), .unsupportedReport)
            return { live, _ throws(DeviceError) in
                try DeviceError.require(accepts(live, requested), .unsupportedReport)
                let change = try live.difference(requested, expecting: prior) { value($0) }
                return change.map { [live.reading.feature.write(function, index(live) + $0.bytes(.bigEndian), fields: [field(live)])] } ?? []
            }
        }
    }
}

extension HIDPP.Device {
    public func call(_ id: UInt16, function: UInt8, arguments: [UInt8] = [], until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Reading {
        try DeviceError.require(function <= UInt8.max >> 4, .unsupportedReport)
        return try await transaction(until: deadline) { transaction async throws(DeviceError) in
            let feature = try DeviceError.require(try await transaction.feature(id), or: .missingFeature(id))
            return try await transaction.query(feature, function, arguments, purpose: .init(operation: .exchange))
        }
    }

    public func write<Value: Sendable, Change: Sendable>(
        _ setting: HIDPP.Setting<Value, Change>, _ change: Change, expecting prior: Value, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<Value, Change> { try await setting.apply(self, change, prior, deadline) }

    public func read<Value: Sendable>(_ query: HIDPP.Query<Value>, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Value { try await transaction(until: deadline, query.perform) }

    public func read<each Value: Sendable>(_ queries: repeat HIDPP.Query<each Value>, timeout: Duration, retries: UInt = 0) async throws(DeviceError) -> (repeat Result<each Value, DeviceError>) {
        func attempt<Output: Sendable>(_ query: HIDPP.Query<Output>, remaining: UInt) async throws(DeviceError) -> Result<Output, DeviceError> {
            try DeviceError.checkCancellation()
            do throws(DeviceError) { return .success(try await read(query, until: connection.watch.now() + timeout)) } catch {
                switch error.stage {
                case .cancelled, .closed, .inputLost, .accessChanged, .staleTarget: throw error
                case .deadline, .unanswered: return remaining == 0 ? .failure(error) : try await attempt(query, remaining: remaining - 1)
                case .busy, .excluded, .openFailed, .unsupportedRoute, .unsupportedReport, .missingFeature, .malformed, .unexpectedReply, .refused, .ambiguousReply, .conflict, .profile, .ioKit,
                    .coreHID, .underlying, .transaction, .cleanup, .aggregate:
                    return .failure(error)
                }
            }
        }
        return (repeat try await attempt(each queries, remaining: retries))
    }
}

extension HIDPP {
    public static func feature(_ id: UInt16) -> Query<Feature?> { Query { transaction async throws(DeviceError) in try await transaction.feature(id) } }

    public static let features = Query<[Result<Feature, DeviceError>]> { transaction async throws(DeviceError) in
        let directory = try await transaction.require(.featureSet)
        return try await transaction.rows(count: transaction.query(directory, 0)[0]) { offset async throws(DeviceError) in
            let reply = try await transaction.query(directory, 1, [offset + 1])
            let feature = Feature(
                target: transaction.target, id: reply.word(0), index: offset + 1, flags: Feature.Flags(rawValue: reply[2]), version: directory.revision > 0 ? reply[ifPresent: 3] : nil)
            return try transaction.directory(transaction.target) { table throws(DeviceError) in try table.record(feature) }
        }
    }
}

extension HIDConnection.Transaction {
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
            let status = await Result { () async throws(DeviceError) -> HIDPP.Feature? in version.isLegacy ? nil : try await feature(HIDPP.Feature.ID.wirelessDeviceStatus.rawValue, on: subject) }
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
        try DeviceError.require(table.version.supportsFeatures, .unsupportedRoute)
        return switch (id, table.indices[id]) {
        case (0, _): .root(subject)
        case (_, 0?): nil
        case (_, let index?) where table.byIndex[index]?.version != nil: table.byIndex[index]
        default: try await lookup(id, on: subject)
        }
    }

    func lookup(_ id: UInt16, on subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Feature? {
        let answer = try await query(.root(subject), 0, id.bytes(.bigEndian))
        return try directory(subject) { table throws(DeviceError) in
            switch answer[0] {
            case 0:
                try DeviceError.require(table.indices[id, default: 0] == 0, .conflict)
                table.indices[id] = 0
                return nil
            case let index: return try table.record(.init(target: subject, id: id, index: index, flags: HIDPP.Feature.Flags(rawValue: answer[1]), version: answer[2]))
            }
        }
    }

    func require(_ id: HIDPP.Feature.ID) async throws(DeviceError) -> HIDPP.Feature { try DeviceError.require(try await feature(id.rawValue), or: .missingFeature(id.rawValue)) }

    func ping(_ subject: HIDConnection.Target) async throws(DeviceError) -> HIDPP.Version {
        do throws(DeviceError) {
            let reply = try await query(.root(subject), 1, [0, 0, .random(in: 1...UInt8.max)])
            return HIDPP.Version(address: reply.report[1], protocolNumber: reply[0], software: reply[1], isLegacy: false)
        } catch {
            return switch error.pingError {
            case (let address, .invalidCommand)?: HIDPP.Version(address: address, protocolNumber: 1, software: 0, isLegacy: true)
            case (let address, .unknownDevice)? where address == target.position: throw retire(subject, with: error.stage)
            case _: throw error.stage
            }
        }
    }

    // --- [REQUESTS]

    func query(_ id: HIDPP.Feature.ID, _ function: UInt8 = 0, minimum: HIDPP.Frame = .short) async throws(DeviceError) -> HIDPP.Reading { try await query(require(id), function, minimum: minimum) }

    func capabilities(_ id: HIDPP.Feature.ID, caching minimum: HIDPP.Frame = .short) async throws(DeviceError) -> HIDPP.Reading {
        switch try session(HIDPP.Session.self, { $0.devices[target]?.capabilities[id.rawValue] }) {
        case let reading? where reading.width >= minimum.length: return reading
        case nil, .some:
            let reading = try await query(id, minimum: minimum)
            try directory(target) { $0.capabilities[id.rawValue] = reading }
            return reading
        }
    }

    func settings(_ feature: HIDPP.Feature, minimum: HIDPP.Frame = .short) async throws(DeviceError) -> (capabilities: HIDPP.Reading, reading: HIDPP.Reading) {
        let capabilities = try await query(feature, 0, minimum: minimum)
        return (capabilities, try await query(feature, 1))
    }

    func query(
        _ feature: HIDPP.Feature, _ function: UInt8, _ arguments: [UInt8] = [], minimum: HIDPP.Frame = .short, purpose: HIDConnection.Purpose = .query
    ) async throws(DeviceError) -> HIDPP.Reading {
        let sent = try await issue(.init(feature: feature, function: function, arguments: arguments), for: purpose)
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
            try DeviceError.require(tag <= (command.feature.isRegister ? 1 : HIDPP.Frame.softwareMask), .ambiguousReply)
            let request = try route.request(command, tag: tag)
            return switch try route.expectation(for: request, at: subject) {
            case let reply? where !pending.blocks(reply, from: origin): (request, reply, tag)
            case nil, .some: try select(tag + 1)
            }
        }
        return try select(tag)
    }
}
