private import AsyncAlgorithms
private import CasePaths
internal import Concurrency
private import Encoding
internal import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public enum Diversion: Sendable {
        case wheel(Wheel.Change, expecting: Wheel)
        case thumbwheel(Thumbwheel.Change, expecting: Thumbwheel)
        case control(Reporting.Change, expecting: Reporting)
    }
}

// --- [FIELDS]

extension HIDPP {
    public enum Field: HIDConnection.Setting {
        case wheelDiversion
        case highResolution
        case wheelInversion
        case thumbwheelDiversion
        case thumbwheelInversion
        case control(UInt16, Reporting.Setting)
        case remap(UInt16)
        case receiverNotification(UInt8)
        case reportInterval
        case sensitivity(UInt8)
        case mode
        case threshold
        case storedThreshold
        case torque
        case name
        case hostName(UInt8)
        case host
        case profile
        case profileData
        case dpiIndex
    }

    struct FieldChange: Sendable {
        let field: Field
        let isOn: Bool

        static func requested(_ choices: KeyValuePairs<Field, Bool?>) -> [Self] { choices.compactMap { field, value in value.map { Self(field: field, isOn: $0) } } }
    }

    protocol Switchable: FeatureReading {
        var eventLengths: Set<Int> { get }
        var reads: [Command] { get }
        var setter: Command { get }

        func value(_ field: Field) -> Bool?
        func write(_ changes: [FieldChange], claim: UUID?) -> HIDConnection.Step
    }

    protocol ModeSwitchable: Switchable {
        static var switches: [(field: Field, offset: Int, bit: UInt8)] { get }

        var mode: [UInt8] { get }

        func supports(_ field: Field) -> Bool
    }
}

extension HIDPP.Switchable {
    var eventLengths: Set<Int> { [20] }

    func changes(_ requested: [HIDPP.FieldChange], expecting prior: Self) throws(DeviceError) -> [HIDPP.FieldChange] {
        try DeviceError.require(requested.allSatisfy { value($0.field) != nil }, .unsupportedReport)
        return try requested.map { choice throws(DeviceError) -> HIDPP.FieldChange? in
            try difference(choice.isOn, expecting: prior) { $0.value(choice.field) }.map { HIDPP.FieldChange(field: choice.field, isOn: $0) }
        }.compactMap(\.self)
    }
}

extension HIDPP.ModeSwitchable {
    var mode: [UInt8] { [reading[0], reading[1], reading[2]] }
    var reads: [HIDPP.Command] { [0, 1].map { function in HIDPP.Command(feature: reading.feature, function: function) } }
    var setter: HIDPP.Command { HIDPP.Command(feature: reading.feature, function: 2) }

    func supports(_: HIDPP.Field) -> Bool { true }

    func value(_ field: HIDPP.Field) -> Bool? { Self.switches.first { $0.field == field && supports(field) }.map { row in reading[row.offset] & row.bit != 0 } }

    func write(_ changes: [HIDPP.FieldChange], claim: UUID?) -> HIDConnection.Step {
        let bytes = mode.enumerated().map { offset, value in
            Self.switches.lazy.filter { $0.offset == offset }.reduce(value) { value, row in changes.first { $0.field == row.field }.map { $0.isOn ? value | row.bit : value & ~row.bit } ?? value }
        }
        return setter.feature.write(setter.function, bytes, fields: changes.map(\.field), storage: claim.map { _ in .temporary }, claim: claim)
    }
}

// --- [CLAIMS]

extension HIDPP {
    struct Installation: Sendable {
        let state: any Switchable
        let requested: [FieldChange]

        init(_ state: any Switchable, _ requested: [FieldChange]) { (self.state, self.requested) = (state, requested) }

        init(_ diversion: Diversion) throws(DeviceError) {
            (state, requested) =
                switch diversion {
                case .wheel(let change, let state): (state, change.fields)
                case .thumbwheel(let change, let state): (state, change.fields)
                case .control(let change, let state): (state, change.remap == nil && change.persistent == nil ? change.fields(of: state.control) : [])
                }
            try DeviceError.require(!requested.isEmpty, .unsupportedReport)
        }
    }

    struct Claims: Sendable {
        struct Claim: Sendable {
            enum Phase: Equatable, Sendable {
                case unchanged
                case pending
                case submitted
                case installed
                case restoring(UUID)
            }

            let state: any Switchable
            let change: FieldChange
            let interval: Duration
            var members: Set<UUID>
            var phase: Phase

            var confirmed: Bool { phase == .unchanged || phase == .installed }
        }

        struct Scope: Sendable {
            let target: HIDConnection.Target
            let interval: Duration
            var released: (error: DeviceError?, cleanup: UUID?)?
        }

        struct Cleanup: Sendable {
            let id: UUID
            let started: ContinuousClock.Instant
            let claims: [Claim]
            let finished = Deferred<Void, Never>()
            var failure: DeviceError?
        }

        private var scopes: [UUID: Scope] = [:]
        private var claims: [Claim] = []
        private var cleanups: [UUID: Cleanup] = [:]
        private var closing = false

        var observesLinks: Bool { claims.contains { $0.change.field == .receiverNotification(1) && $0.confirmed } }
        var restorations: [Deferred<Void, Never>] { cleanups.values.map(\.finished) }

        func hasClaims(on target: HIDConnection.Target) -> Bool { claims.contains { $0.state.target == target } }

        mutating func begin(_ id: UUID, on target: HIDConnection.Target, interval: Duration) throws(DeviceError) {
            try DeviceError.require(!closing, .closed)
            scopes[id] = Scope(target: target, interval: interval)
        }

        @discardableResult func active(_ id: UUID) throws(DeviceError) -> Scope { try DeviceError.require(scopes[id].flatMap { $0.released == nil ? $0 : nil }, or: .closed) }

        mutating func reserve(_ installation: Installation, live: any Switchable, scope id: UUID) throws(DeviceError) -> [FieldChange] {
            let scope = try active(id)
            try DeviceError.require(live.target == scope.target && installation.state.target == scope.target, .staleTarget)
            return try installation.requested.map { change throws(DeviceError) -> FieldChange? in
                let current = try DeviceError.require(live.value(change.field), or: .unsupportedReport)
                switch claims.firstIndex(where: { $0.state.target == scope.target && $0.change.field == change.field }) {
                case let index?:
                    let prior = claims[index]
                    try DeviceError.require(prior.confirmed && prior.change.isOn == change.isOn, .busy)
                    try DeviceError.require(current == change.isOn, .conflict)
                    claims[index].members.insert(id)
                    return nil
                case nil:
                    try DeviceError.require(current == installation.state.value(change.field), .conflict)
                    claims.append(Claim(state: live, change: change, interval: scope.interval, members: [id], phase: current == change.isOn ? .unchanged : .pending))
                    return current == change.isOn ? nil : change
                }
            }.compactMap(\.self)
        }

        mutating func admit(_ command: (index: UInt8, function: UInt8, device: HIDConnection.Target), request: HIDReport, claim: UUID?, restoring: Bool) throws(DeviceError) {
            let touched = claims.indices.filter { index in
                let (subject, setter) = (claims[index].state.target, claims[index].state.setter)
                let reset = setter.feature.id == 0x1B04 && command.function == 5
                return subject.position == command.device.position && command.index == setter.feature.index
                    && (reset || command.function == setter.function && request.wireBytes.dropFirst(4).starts(with: setter.arguments))
            }
            let isOwner = claim.map { claim in restoring ? touched.contains { claims[$0].phase == .restoring(claim) } : scopes[claim].map { $0.released == nil } == true }
            try DeviceError.require(isOwner ?? touched.isEmpty, claim == nil ? .busy : restoring ? .staleTarget : .closed)
            touched.filter { claims[$0].phase == .pending }.forEach { claims[$0].phase = .submitted }
        }

        mutating func settle(_ scope: UUID, accepted: Bool) {
            claims.indices.filter { claims[$0].phase == .submitted && claims[$0].members.contains(scope) }.forEach { claims[$0].phase = accepted ? .installed : .pending }
        }

        mutating func confirm(_ installation: Installation, live: any Switchable, scope id: UUID) throws(DeviceError) {
            try active(id)
            try DeviceError.require(installation.requested.allSatisfy { live.value($0.field) == $0.isOn }, .conflict)
            settle(id, accepted: true)
        }

        mutating func release(_ id: UUID?, target: HIDConnection.Target? = nil, error: DeviceError? = nil, closing: Bool = false, now: ContinuousClock.Instant) -> Cleanup? {
            self.closing = self.closing || closing
            let cleanup = UUID()
            let retiring = Set(scopes.filter { key, scope in scope.released == nil && (id == nil || key == id) && (target == nil || scope.target == target) }.keys)
            claims = claims.compactMap { claim -> Claim? in
                let members = claim.members.subtracting(retiring)
                let phase: Claim.Phase? =
                    switch (members.isEmpty, claim.phase) {
                    case (true, .pending), (true, .unchanged): nil
                    case (true, .installed), (true, .submitted): .restoring(cleanup)
                    default: claim.phase
                    }
                return phase.map { Claim(state: claim.state, change: claim.change, interval: claim.interval, members: members, phase: $0) }
            }
            let changed = claims.filter { $0.phase == .restoring(cleanup) }
            let started = changed.isEmpty ? nil : Cleanup(id: cleanup, started: now, claims: changed.reversed())
            cleanups[cleanup] = started
            retiring.forEach { scope in scopes[scope]?.released = (error, started?.id) }
            return started
        }

        mutating func finish(_ cleanup: Cleanup, failure: DeviceError?) {
            claims.removeAll { $0.phase == .restoring(cleanup.id) }
            cleanups[cleanup.id]?.failure = failure
        }

        func restoration(of id: UUID) -> Deferred<Void, Never>? { scopes[id]?.released?.cleanup.flatMap { cleanups[$0]?.finished } }

        mutating func take(_ id: UUID) -> DeviceError? {
            let released = scopes.removeValue(forKey: id)?.released
            let failure =
                closing
                ? nil
                : released?.cleanup.flatMap { cleanup in
                    let result = cleanups[cleanup]?.failure.take()
                    cleanups[cleanup] = scopes.values.contains { $0.released?.cleanup == cleanup } ? cleanups[cleanup] : nil
                    return result
                }
            return closing ? .closed : failure ?? released?.error
        }

        mutating func transfer() -> DeviceError? {
            let failures = closing ? exchange(&cleanups, with: [:]).values.map(\.failure) : []
            scopes = closing ? [:] : scopes
            return DeviceError(failures)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func withReporting<Value: Sendable>(
        _ changes: [HIDPP.Diversion], until deadline: ContinuousClock.Instant, restorationTimeout: Duration, _ body: @Sendable (UInt64) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        let installations = try changes.map { change throws(DeviceError) in try HIDPP.Installation(change) }
        try DeviceError.require(!changes.isEmpty && restorationTimeout > .zero, .unsupportedReport)
        try DeviceError.require(installations.allSatisfy { $0.state.target == target }, .staleTarget)
        let scope = UUID()
        return try await DeviceError.withCleanup { () async throws(DeviceError) in
            let installedThrough = try await turn(until: deadline) { turn async throws(DeviceError) in
                try turn.with { state throws(DeviceError) in try state.claims.begin(scope, on: target, interval: restorationTimeout) }
                try await installations.async.forEach { installation async throws(DeviceError) in
                    try await turn.install(installation, over: try await installation.state.reread(on: turn), scope: scope)
                }
                return try turn.with { state throws(DeviceError) in
                    try state.claims.active(scope)
                    return state.capture.ordinal
                }
            }
            return try await withTaskCancellationHandler { () async throws(DeviceError) in
                try DeviceError.checkCancellation()
                return try await body(installedThrough)
            } onCancel: {
                connection.release(scope, error: .cancelled)
            }
        } cleanup: { () async throws(DeviceError) in
            try await connection.finish(scope)
        }
    }

    func set<State: HIDPP.Switchable, Change: Sendable>(
        _ change: Change, _ requested: [HIDPP.FieldChange], expecting state: State, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<State, Change> {
        try await connection.edit(change, of: target, expecting: state, until: deadline) { live, _ throws(DeviceError) in
            let changes = try live.changes(requested, expecting: state)
            return changes.isEmpty ? [] : [live.write(changes, claim: nil)]
        }
    }
}

extension HIDPP.Receiver {
    public func observeLinks(until deadline: ContinuousClock.Instant, restorationTimeout: Duration) async throws(DeviceError) {
        try DeviceError.require(kind == .unifying && restorationTimeout > .zero, .unsupportedRoute)
        let scope = UUID()
        let interruption = await DeviceError.failure { () async throws(DeviceError) in
            try await turn(until: deadline) { turn async throws(DeviceError) in
                try turn.with { state throws(DeviceError) in
                    try DeviceError.require(!state.claims.observesLinks, .busy)
                    try state.claims.begin(scope, on: target, interval: restorationTimeout)
                }
                let live = HIDPP.Notifications(reading: try await turn.query(.register(0x81, on: target), 0))
                try await turn.install(.init(live, HIDPP.Notifications.switches.map { .init(field: $0.field, isOn: true) }), over: live, scope: scope)
                _ = try await turn.query(.register(0x80, on: target), 2, [2, 0, 0])
            }
        }
        let failure = interruption == nil ? nil : await DeviceError.failure { () async throws(DeviceError) in try await connection.finish(scope) }
        try DeviceError([interruption, failure])?.raise()
    }
}

extension HIDConnection {
    fileprivate func finish(_ scope: UUID) async throws(DeviceError) {
        release(scope)
        _ = await state.withLock { $0.claims.restoration(of: scope) }?.wait()
        try state.withLock { $0.claims.take(scope) }?.raise()
    }

    fileprivate func release(_ scope: UUID, error: DeviceError? = nil) {
        let now = watch.now()
        restore([state.withLock { $0.claims.release(scope, error: error, now: now) }])
    }

    func restore(_ cleanup: HIDPP.Claims.Cleanup) async {
        let failures = await Array(cleanup.claims.async.map { [self] claim in await DeviceError.failure { () async throws(DeviceError) in try await restore(claim, for: cleanup) } })
        let failure = DeviceError(failures)
        state.withLock { $0.claims.finish(cleanup, failure: failure) }
        cleanup.finished.resolve()
    }

    private func restore(_ claim: HIDPP.Claims.Claim, for cleanup: HIDPP.Claims.Cleanup) async throws(DeviceError) {
        let (target, original) = (claim.state.target, HIDPP.FieldChange(field: claim.change.field, isOn: !claim.change.isOn))
        try await turn(to: target, until: cleanup.started.advanced(by: claim.interval), restoring: true) { turn async throws(DeviceError) in
            let live = try await claim.state.reread(on: turn)
            try DeviceError.require(live.value(original.field) == claim.change.isOn, .conflict)
            try await turn.verifyOccupant(target)
            try await live.write([original], claim: cleanup.id).perform(turn)
            let confirmed = try await live.reread(on: turn)
            try DeviceError.require(confirmed.value(original.field) == original.isOn, .conflict)
        }
    }
}

extension HIDConnection.Turn {
    func observesLinks() throws(DeviceError) -> Bool { try with { $0.claims.observesLinks && $0.observes(0x10) } }

    fileprivate func install(_ installation: HIDPP.Installation, over live: any HIDPP.Switchable, scope: UUID) async throws(DeviceError) {
        let ids = try session(HIDPP.Session.self) { $0.input }.filter { live.eventLengths.contains(HIDPP.length($0)) }
        try DeviceError.require(try ids.isEmpty ? false : with { state in ids.allSatisfy(state.observes) }, .unsupportedRoute)
        let changes = try with { state throws(DeviceError) in try state.claims.reserve(installation, live: live, scope: scope) }
        switch changes.first {
        case .some: try await apply(changes, of: installation, over: live, scope: scope)
        case nil: ()
        }
    }

    private func apply(_ changes: [HIDPP.FieldChange], of installation: HIDPP.Installation, over live: any HIDPP.Switchable, scope: UUID) async throws(DeviceError) {
        try (live.reads + [live.setter]).forEach { command throws(DeviceError) in _ = try exchange(command) }
        try await verifyOccupant(live.target)
        do throws(DeviceError) { try await live.write(changes, claim: scope).perform(self) } catch {
            switch error {
            case .transaction(let write, let cause) where cause.is(\.refused) || write.submission.failure?.isUnresolved == false: try with { $0.claims.settle(scope, accepted: false) }
            default: ()
            }
            throw error
        }
        let confirmed = try await live.reread(on: self)
        try with { state throws(DeviceError) in try state.claims.confirm(installation, live: confirmed, scope: scope) }
    }
}
