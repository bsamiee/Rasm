private import Algorithms
private import AsyncAlgorithms
private import CasePathsCore
internal import Concurrency
private import Encoding
internal import Foundation
private import Synchronization
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    struct FieldChange: Sendable {
        let field: Field
        let isOn: Bool

        static func requested(_ choices: KeyValuePairs<Field, Bool?>) -> [Self] { choices.compactMap { field, value in value.map { Self(field: field, isOn: $0) } } }
    }

    protocol FlagReading: FeatureReading {
        var eventFrames: [HIDPP.Frame] { get }
        var reads: [Command] { get }
        var setter: Command { get }

        func value(_ field: Field) -> Bool?
        func preserves(_ change: FieldChange, in request: HIDReport) -> Bool
        func write(_ changes: [FieldChange], claim: UUID?) -> HIDConnection.Step
    }

    protocol ModeReading: FlagReading {
        static var flags: [(field: Field, offset: Int, bit: UInt8)] { get }

        var mode: [UInt8] { get }

        func supports(_ field: Field) -> Bool
    }

    public enum Diversion: Sendable {
        case wheel(Wheel.Change, expecting: Wheel)
        case thumbwheel(Thumbwheel.Change, expecting: Thumbwheel)
        case control(Reporting.Change, expecting: Reporting)

        fileprivate var installation: (state: any FlagReading, requested: [FieldChange]) {
            switch self {
            case .wheel(let change, let state): (state, change.fields)
            case .thumbwheel(let change, let state): (state, change.fields)
            case .control(let change, let state): (state, change.remap == nil && change.settings[.persistent] == nil ? change.fields(of: state.control) : [])
            }
        }
    }

    struct Claims: Sendable {
        fileprivate struct Claim: Sendable {
            enum Phase: Equatable, Sendable {
                case unchanged
                case pending
                case submitted(UUID)
                case installed
            }

            var state: any FlagReading
            let change: FieldChange
            var members: [UUID]
            var phase: Phase
            var cleanup: UUID?

            var isConfirmed: Bool { cleanup == nil && (phase == .unchanged || phase == .installed) }
            var needsRestoration: Bool { phase != .pending && phase != .unchanged }
            var control: Control.ID? { change.field.control?.0 }

            func targets(_ request: HIDReport, editing fields: [Field]) -> Bool {
                control.map { id in
                    let destination = Reporting.destination(in: request)
                    return id == Control.ID(request.word(at: Frame.headerLength)) || destination != 0 && (fields.isEmpty || destination == id)
                } ?? true
            }

            func preserves(_ request: HIDReport, editing fields: [Field], restoring live: (any FlagReading)? = nil) -> Bool {
                let value = isConfirmed ? change.isOn : live?.value(change.field)
                return !fields.contains(change.field) && value.map { state.preserves(.init(field: change.field, isOn: $0), in: request) } == true
            }
        }

        fileprivate struct Scope: Sendable {
            let target: HIDConnection.Target
            let interval: Duration
            let isForConnection: Bool
            var released: (error: DeviceError?, finished: Deferred<Void, Never>?)?
            var failure: DeviceError?
        }

        struct Cleanup: Sendable {
            let fields: [(owner: UUID, target: HIDConnection.Target, field: Field, deadline: ContinuousClock.Instant)]
            let finished = Deferred<Void, Never>()

            func start(on connection: HIDConnection) {
                Task {
                    await fields.async.forEach { owner, target, field, deadline in
                        let failure = await DeviceError.failure { () async throws(DeviceError) in try await connection.restore(field, on: target, for: owner, until: deadline) }
                        connection.state.withLock { $0.hidpp?.claims.finish(field, for: owner, failure: failure) }
                    }
                    finished.resolve()
                }
            }
        }

        private var scopes: [UUID: Scope] = [:]
        private var claims: [Claim] = []
        private var isClosing = false

        fileprivate var observesLinks: Bool { Notifications.flags.allSatisfy { row in claims.contains { $0.change.field == row.field && $0.change.isOn && $0.isConfirmed } } }
        var restorations: [Deferred<Void, Never>] { scopes.values.compactMap(\.released?.finished).uniqued(on: ObjectIdentifier.init) }

        func hasClaims(on target: HIDConnection.Target, control: Control.ID? = nil) -> Bool { claims.contains { $0.state.target == target && (control == nil || $0.control == control) } }

        fileprivate mutating func begin(_ id: UUID, on target: HIDConnection.Target, interval: Duration, forConnection: Bool) throws(DeviceError) {
            try DeviceError.require(!isClosing, .closed)
            try DeviceError.require(!forConnection || !scopes.values.contains { $0.isForConnection && $0.target == target && $0.released == nil }, .busy)
            scopes[id] = Scope(target: target, interval: interval, isForConnection: forConnection)
        }

        @discardableResult fileprivate func active(_ id: UUID) throws(DeviceError) -> Scope {
            let scope = try DeviceError.require(scopes[id], or: .closed)
            try DeviceError.require(scope.released == nil, scope.released?.error ?? .closed)
            return scope
        }

        fileprivate mutating func reserve(
            _ requested: [FieldChange], expecting prior: any FlagReading, live: any FlagReading, scope id: UUID
        ) throws(DeviceError) -> (changes: [FieldChange], shared: Bool) {
            let scope = try active(id)
            try DeviceError.require(live.target == scope.target && prior.target == scope.target, .staleTarget)
            let matching = claims.indices.filter { claims[$0].state.target == scope.target }.keyed { claims[$0].change.field }
            let added = try requested.map { change throws(DeviceError) -> Claim? in
                let current = try DeviceError.require(live.value(change.field), or: .unsupportedReport)
                switch matching[change.field] {
                case let index?:
                    let existing = claims[index]
                    try DeviceError.require(existing.isConfirmed && existing.change.isOn == change.isOn, .busy)
                    try DeviceError.require(current == change.isOn, .conflict)
                    return nil
                case nil:
                    let diverted =
                        switch change.field {
                        case .wheelDiversion, .thumbwheelDiversion: current
                        case .control(let control, .diverted): current || live.value(.control(control, .persistent)) == true
                        default: false
                        }
                    try DeviceError.require(!diverted, .busy)
                    try DeviceError.require(current == prior.value(change.field), .conflict)
                    return Claim(state: live, change: change, members: [id], phase: current == change.isOn ? .unchanged : .pending)
                }
            }.compactMap(\.self)
            requested.compactMap { matching[$0.field] }.filter { !claims[$0].members.contains(id) }.forEach { claims[$0].members.append(id) }
            claims += added
            return (added.filter { $0.phase == .pending }.map(\.change), added.isEmpty)
        }

        mutating func admit(_ command: (index: UInt8, function: UInt8, device: HIDConnection.Target), request: HIDReport, claim: UUID?, restoring: Bool, fields: [Field]) throws(DeviceError) {
            let touched = claims.indices.filter { index in
                let setter = claims[index].state.setter
                let matches = command.index == setter.feature.index || setter.feature.isRegister && command.index == 0x82
                return claims[index].state.target == command.device && matches && command.function == setter.function && claims[index].targets(request, editing: fields)
            }
            switch claim {
            case let cleanup? where restoring:
                let owner = try DeviceError.require(touched.first { claims[$0].cleanup == cleanup && fields == [claims[$0].change.field] }, or: .staleTarget)
                let live = claims[owner].state
                try DeviceError.require(claims[owner].needsRestoration && live.value(claims[owner].change.field) == claims[owner].change.isOn, .conflict)
                try DeviceError.require(touched.allSatisfy { $0 == owner || claims[$0].preserves(request, editing: fields, restoring: live) }, .conflict)
            case let id?:
                try DeviceError.require(try active(id).target == command.device, .staleTarget)
                let pending = touched.filter { claims[$0].phase == .pending && claims[$0].members.contains(id) && fields.contains(claims[$0].change.field) }
                try DeviceError.require(!pending.isEmpty && pending.count == fields.count, .staleTarget)
                try DeviceError.require(touched.allSatisfy { pending.contains($0) || claims[$0].preserves(request, editing: fields) }, .conflict)
                pending.forEach { claims[$0].phase = .submitted(id) }
            case nil: try DeviceError.require(touched.allSatisfy { !fields.isEmpty && claims[$0].preserves(request, editing: fields) }, .busy)
            }
        }

        fileprivate mutating func settle(_ scope: UUID, as phase: (FieldChange) -> Claim.Phase) {
            claims.indices.filter { claims[$0].phase == .submitted(scope) }.forEach { claims[$0].phase = phase(claims[$0].change) }
        }

        mutating func revoke(_ cause: DeviceError, where expired: (HIDConnection.Target) -> Bool) {
            claims.removeAll { expired($0.state.target) }
            scopes = scopes.compactMapValues { scope in
                switch scope.released {
                case nil where expired(scope.target): scope.isForConnection ? nil : Scope(target: scope.target, interval: scope.interval, isForConnection: false, released: (cause, nil))
                default: scope
                }
            }
        }

        mutating func release(_ id: UUID?, error: DeviceError? = nil, closing: Bool = false, now: ContinuousClock.Instant) -> Cleanup? {
            isClosing = isClosing || closing
            let retiring = scopes.filter { key, scope in scope.released == nil && (id == nil || key == id) }
            switch error {
            case let cause? where cause.revokesAccess:
                revoke(cause) { _ in true }
                return nil
            case _ where retiring.isEmpty: return nil
            default: return retire(retiring, error: error, now: now)
            }
        }

        private mutating func retire(_ retiring: [UUID: Scope], error: DeviceError?, now: ContinuousClock.Instant) -> Cleanup? {
            claims = claims.compactMap { claim in
                let members = claim.members.filter { retiring[$0] == nil }
                let owner = claim.cleanup ?? (members.isEmpty && claim.needsRestoration ? claim.members.last : nil)
                return members.isEmpty && owner == nil ? nil : Claim(state: claim.state, change: claim.change, members: members, phase: claim.phase, cleanup: owner)
            }
            let fields = claims.reversed().compactMap { claim in
                claim.cleanup.flatMap { owner in retiring[owner].map { (owner: owner, target: $0.target, field: claim.change.field, deadline: now.advanced(by: $0.interval)) } }
            }
            let started = fields.isEmpty ? nil : Cleanup(fields: fields)
            let owners = Set(fields.map { $0.owner })
            retiring.keys.forEach { scopes[$0]?.released = (error, owners.contains($0) ? started?.finished : nil) }
            return started
        }

        fileprivate mutating func finish(_ field: Field, for owner: UUID, failure: DeviceError?) {
            claims.removeAll { $0.cleanup == owner && $0.change.field == field }
            let previous = scopes[owner]?.failure
            scopes[owner]?.failure = DeviceError([previous, failure])
        }

        fileprivate mutating func restoring<Value>(_ field: Field, for owner: UUID, _ operation: (inout Claim) -> Value) throws(DeviceError) -> Value {
            let index = try DeviceError.require(claims.firstIndex { $0.cleanup == owner && $0.change.field == field }, or: .staleTarget)
            return operation(&claims[index])
        }

        fileprivate func restoration(of id: UUID) -> Deferred<Void, Never>? { scopes[id]?.released?.finished }

        fileprivate mutating func take(_ id: UUID, acknowledging cause: DeviceError?) -> DeviceError? {
            let scope = isClosing ? nil : scopes.removeValue(forKey: id)
            let reason = isClosing ? DeviceError.closed : scope?.released?.error
            let interruption = reason.flatMap { reason in cause?.errors.contains { $0.stage == reason } == true ? nil : reason }
            return DeviceError([interruption, scope?.failure])
        }

        mutating func transfer() -> DeviceError? { isClosing ? DeviceError(exchange(&scopes, with: [:]).values.map(\.failure)) : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.FlagReading {
    var eventFrames: [HIDPP.Frame] { [.long] }

    func changes(_ requested: [HIDPP.FieldChange], expecting prior: Self) throws(DeviceError) -> [HIDPP.FieldChange] {
        try DeviceError.require(requested.allSatisfy { value($0.field) != nil }, .unsupportedReport)
        return try requested.filter { choice throws(DeviceError) in try difference(choice.isOn, expecting: prior) { $0.value(choice.field) } != nil }
    }
}

extension HIDPP.ModeReading {
    var mode: [UInt8] { (0..<HIDPP.Frame.short.capacity).map { reading[$0] } }
    var reads: [HIDPP.Command] { [0, 1].map { function in HIDPP.Command(feature: reading.feature, function: function) } }
    var setter: HIDPP.Command { HIDPP.Command(feature: reading.feature, function: 2) }

    func supports(_: HIDPP.Field) -> Bool { true }

    func enabled(_ field: HIDPP.Field) -> Bool { value(field, in: reading.report) == true }
    func value(_ field: HIDPP.Field) -> Bool? { supports(field) ? value(field, in: reading.report) : nil }
    func preserves(_ change: HIDPP.FieldChange, in request: HIDReport) -> Bool { value(change.field, in: request) == change.isOn }

    private func value(_ field: HIDPP.Field, in report: HIDReport) -> Bool? {
        Self.flags.first { $0.field == field }.flatMap { row in report[ifPresent: HIDPP.Frame.headerLength + row.offset].map { $0 & row.bit != 0 } }
    }

    func write(_ changes: [HIDPP.FieldChange], claim: UUID?) -> HIDConnection.Step {
        let bytes = mode.enumerated().map { offset, value in
            Self.flags.lazy.filter { $0.offset == offset }.reduce(value) { value, row in changes.first { $0.field == row.field }.map { $0.isOn ? value | row.bit : value & ~row.bit } ?? value }
        }
        return setter.feature.write(setter.function, bytes, fields: changes.map(\.field), storage: claim.map { _ in .temporary }, claim: claim)
    }
}

extension DeviceError {
    fileprivate var isUnwritten: Bool {
        switch self {
        case .transaction(let write, let cause): cause.is(\.refused) || write.acknowledgment?.failure?.is(\.refused) == true || write.submission.failure?.isUnresolved == false
        default: false
        }
    }
}

extension HIDPP.Device {
    public func withReporting<Value: Sendable>(
        _ changes: [HIDPP.Diversion], until deadline: ContinuousClock.Instant, restorationTimeout: Duration, _ body: @Sendable (UInt64) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        let installations = changes.map(\.installation)
        try DeviceError.require(!installations.isEmpty && installations.allSatisfy { !$0.requested.isEmpty } && restorationTimeout > .zero, .unsupportedReport)
        try DeviceError.require(installations.allSatisfy { $0.state.target == target }, .staleTarget)
        return try await reporting(until: deadline, restorationTimeout: restorationTimeout, body) { transaction, scope async throws(DeviceError) in
            try await installations.async.forEach { state, requested async throws(DeviceError) in
                _ = try await transaction.install(requested, expecting: state, over: state.reread(on: transaction), scope: scope)
            }
        }
    }
}

extension HIDPP.Setting where Value: HIDPP.FlagReading {
    init(fields: @escaping @Sendable (Change) -> [HIDPP.FieldChange]) {
        self.init { state, change in
            let requested = fields(change)
            return { live, _ throws(DeviceError) in
                let changes = try live.changes(requested, expecting: state)
                return changes.isEmpty ? [] : [live.write(changes, claim: nil)]
            }
        }
    }
}

extension HIDPP.Receiver {
    public func observeLinks(until deadline: ContinuousClock.Instant, restorationTimeout: Duration) async throws(DeviceError) {
        try await links(until: deadline, restorationTimeout: restorationTimeout, forConnection: true) { _ in () }
    }

    public func withLinkObservation<Value: Sendable>(
        until deadline: ContinuousClock.Instant, restorationTimeout: Duration, _ body: @Sendable (UInt64) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value { try await links(until: deadline, restorationTimeout: restorationTimeout, forConnection: false, body) }

    private func links<Value: Sendable>(
        until deadline: ContinuousClock.Instant, restorationTimeout: Duration, forConnection: Bool, _ body: @Sendable (UInt64) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try DeviceError.require(kind == .unifying && restorationTimeout > .zero, .unsupportedRoute)
        return try await reporting(until: deadline, restorationTimeout: restorationTimeout, forConnection: forConnection, body) { transaction, scope async throws(DeviceError) in
            let live = HIDPP.Notifications(reading: try await transaction.query(.register(0x81, on: target), 0))
            try transaction.session(HIDPP.Session.self) { $0.record(live) }
            let shared = try await transaction.install(HIDPP.Notifications.flags.map { .init(field: $0.field, isOn: true) }, expecting: live, over: live, scope: scope)
            let arrivals: (() async throws(DeviceError) -> Void)? =
                shared
                ? nil
                : { () async throws(DeviceError) in
                    try transaction.session(HIDPP.Session.self) { $0.beginLinkObservation() }
                    _ = try await transaction.query(live.setter.feature, 2, [2])
                }
            try await arrivals?()
        }
    }
}

extension HIDConnection.Peripheral {
    fileprivate func reporting<Value: Sendable>(
        until deadline: ContinuousClock.Instant, restorationTimeout: Duration, forConnection: Bool = false, _ body: @Sendable (UInt64) async throws(DeviceError) -> Value,
        installing install: @Sendable (HIDConnection.Transaction, UUID) async throws(DeviceError) -> Void
    ) async throws(DeviceError) -> Value {
        let scope = UUID()
        let outcome = await Result { () async throws(DeviceError) in
            let value = try await withTaskCancellationHandler { () async throws(DeviceError) in
                let installedThrough = try await transaction(until: deadline) { transaction async throws(DeviceError) in
                    try transaction.session(HIDPP.Session.self) { session throws(DeviceError) in try session.claims.begin(scope, on: target, interval: restorationTimeout, forConnection: forConnection)
                    }
                    try await install(transaction, scope)
                    return try transaction.with { state throws(DeviceError) in
                        try DeviceError.require(state.hidpp, or: .staleTarget).claims.active(scope)
                        return connection.ordinal.load(ordering: .acquiring)
                    }
                }
                try DeviceError.checkCancellation()
                return try await body(installedThrough)
            } onCancel: {
                connection.release(scope, error: .cancelled)
            }
            try DeviceError.checkCancellation()
            return value
        }
        let retained = forConnection && outcome.failure == nil
        let cleanup = retained ? nil : await withTaskCancellationShield { await connection.finish(scope, acknowledging: outcome.failure) }
        return try outcome.joined(with: cleanup)
    }
}

extension HIDConnection {
    fileprivate func finish(_ scope: UUID, acknowledging cause: DeviceError?) async -> DeviceError? {
        release(scope)
        _ = await state.withLock { $0.hidpp?.claims.restoration(of: scope) }?.wait()
        return state.withLock { $0.hidpp?.claims.take(scope, acknowledging: cause) }
    }

    fileprivate func release(_ scope: UUID, error: DeviceError? = nil) {
        let now = watch.now()
        state.withLock { $0.hidpp?.claims.release(scope, error: error, now: now) }?.start(on: self)
    }

    fileprivate func restore(_ field: HIDPP.Field, on target: Target, for cleanup: UUID, until deadline: ContinuousClock.Instant) async throws(DeviceError) {
        try await transaction(to: target, until: deadline, restoring: true) { transaction async throws(DeviceError) in
            let claim = try transaction.session(HIDPP.Session.self) { session throws(DeviceError) in try session.claims.restoring(field, for: cleanup) { $0 } }
            try DeviceError.require(claim.needsRestoration, .staleTarget)
            let original = HIDPP.FieldChange(field: field, isOn: !claim.change.isOn)
            let live = try await claim.state.reread(on: transaction)
            let current = try DeviceError.require(live.value(field), or: .conflict)
            switch claim.phase {
            case .submitted where current == original.isOn: return
            default: try DeviceError.require(current == claim.change.isOn, .conflict)
            }
            try await transaction.verifyOccupant(target)
            try transaction.session(HIDPP.Session.self) { session throws(DeviceError) in try session.claims.restoring(field, for: cleanup) { $0.state = live } }
            try await live.write([original], claim: cleanup).perform(transaction)
            let confirmed = try await live.reread(on: transaction)
            try DeviceError.require(confirmed.value(field) == original.isOn, .conflict)
        }
    }
}

extension HIDConnection.Transaction {
    func observesLinks() throws(DeviceError) -> Bool { try with { state in state.observes(HIDPP.Frame.short.rawValue) && state.hidpp.map { $0.claims.observesLinks && $0.tracks(target) } == true } }

    fileprivate func install(_ requested: [HIDPP.FieldChange], expecting prior: any HIDPP.FlagReading, over live: any HIDPP.FlagReading, scope: UUID) async throws(DeviceError) -> Bool {
        let (changes, shared) = try with { state throws(DeviceError) in
            let frames = state.hidpp?.input.filter(live.eventFrames.contains) ?? []
            try DeviceError.require(!frames.isEmpty && frames.allSatisfy { state.observes($0.rawValue) }, .unsupportedRoute)
            return try DeviceError.require(state.hidpp?.claims.reserve(requested, expecting: prior, live: live, scope: scope), or: .staleTarget)
        }
        switch changes.first {
        case nil: return shared
        case .some: try await write(changes, requested: requested, live: live, scope: scope)
        }
        return shared
    }

    private func write(_ changes: [HIDPP.FieldChange], requested: [HIDPP.FieldChange], live: any HIDPP.FlagReading, scope: UUID) async throws(DeviceError) {
        try (live.reads + [live.setter]).forEach { command throws(DeviceError) in _ = try exchange(command) }
        try await verifyOccupant(live.target)
        do throws(DeviceError) { try await live.write(changes, claim: scope).perform(self) } catch where error.isUnwritten {
            connection.state.withLock { $0.hidpp?.claims.settle(scope) { _ in .pending } }
            throw error
        }
        let confirmed = try await live.reread(on: self)
        try session(HIDPP.Session.self) { session throws(DeviceError) in
            session.claims.settle(scope) { change in confirmed.value(change.field).map { $0 == change.isOn ? .installed : .pending } ?? .submitted(scope) }
            try session.claims.active(scope)
            try DeviceError.require(requested.allSatisfy { confirmed.value($0.field) == $0.isOn }, .conflict)
        }
    }
}
