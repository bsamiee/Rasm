internal import Algorithms
public import CasePaths
internal import Concurrency
internal import Encoding
internal import IOKit
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

extension PointerFilter {
    public struct Update: Equatable, Sendable {
        @CasePathable @dynamicMemberLookup public enum Attempt: Codable, Equatable, Sendable {
            case unchanged
            case skipped(PointerError)
            case service(Bool)
            case registry(Int32)

            public var isAccepted: Bool { self == .service(true) || self == .registry(KERN_SUCCESS) }

            fileprivate func failure(at address: Address) -> PointerError? {
                switch self {
                case .skipped(let failure): failure
                case .service, .registry: isAccepted ? nil : .refused(address)
                case .unchanged: nil
                }
            }
        }

        @CasePathable @dynamicMemberLookup fileprivate enum Ownership: Codable, Equatable, Sendable {
            case untouched
            case displaced
            case installed(Value, previous: Value? = nil)

            var value: Value? { self[case: \.installed]?.0 }

            func observing(_ reading: Observation) -> Self {
                switch (self, reading) {
                case (_, .unavailable), (_, .malformed), (.untouched, _), (.displaced, _): self
                case (.installed(let value, _), _) where reading.matches(value): .installed(value)
                case (.installed(_, let prior?), _) where reading.matches(prior): .installed(prior)
                case (.installed, _): .displaced
                }
            }
        }

        fileprivate struct Step {
            let address: Address
            let original: Observation
            let encoded: Value?
            let attempt: Attempt
        }

        public struct Field: Codable, Equatable, Sendable {
            public let address: Address
            public let original: Observation
            public let encoded: Value?
            public let attempt: Attempt
            public let observed: Observation
            fileprivate let ownership: Ownership

            public var failure: PointerError? {
                switch (attempt.failure(at: address), observed, encoded) {
                case (let error?, _, _), (_, .unavailable(let error?), _): error
                case (_, _, let value?): observed.matches(value) ? nil : .unconfirmed(address)
                default: nil
                }
            }

            fileprivate func followed(by next: Self?, effective: Result<Snapshot, PointerError>) -> Self {
                let before = next.map { ownership.observing($0.original) } ?? ownership
                let baseline = before.value == nil ? next?.original ?? original : original
                let latest = next ?? self
                let live = effective.success?.reading(address) ?? .unavailable(effective.failure)
                let replacement: Ownership =
                    switch next?.ownership {
                    case .installed(let value, let prior): .installed(value, previous: prior ?? before.value)
                    case .displaced: .displaced
                    case .untouched, nil: before
                    }
                let current = next?.original == live && next?.ownership.value != nil ? replacement : replacement.observing(live)
                let reverted = current.value.map { baseline.matches($0) && live.matches($0) } == true
                return Self(address: address, original: baseline, encoded: latest.encoded, attempt: latest.attempt, observed: live, ownership: reverted ? .untouched : current)
            }

            fileprivate func restore(registry: Address, through port: Port) -> Step {
                let value = original.value ?? (address == registry && original == .absent ? .array([]) : nil)
                let current = ownership == .untouched ? observed : port.read(address)
                let attempt: Attempt =
                    switch (ownership, current.failure(at: address), value) {
                    case (.untouched, _, _): .unchanged
                    case (.displaced, _, _): .skipped(.conflict(address))
                    case (.installed, let failure?, _): .skipped(failure)
                    case (.installed, _, _) where current == original: .unchanged
                    case (.installed, _, let value?) where current.matches(value): .unchanged
                    case (.installed, _, _) where ownership.observing(current) == .displaced: .skipped(.conflict(address))
                    case (.installed, _, nil): .skipped(.unrestorable(address))
                    case (.installed, _, let value?): port.write(address, value)
                    }
                return Step(address: address, original: current, encoded: value, attempt: attempt)
            }
        }

        public let serviceID: UInt64
        public let subject: Subject
        public let fields: [Field]
        public let effective: Result<Snapshot, PointerError>
        fileprivate let selector: Observation

        public var confirmed: Snapshot {
            get throws(PointerError) {
                let failures = fields.map(\.failure) + [effective.failure]
                try PointerError(Array(failures.uniqued()))?.raise()
                return try effective.get()
            }
        }

        public func isIntact(in snapshot: Snapshot) -> Bool {
            fields.allSatisfy { field in field.ownership != .displaced && (field.ownership == .untouched || snapshot.reading(field.address) == field.observed) }
        }

        public func coalescing(_ next: Self) throws(PointerError) -> Self {
            try PointerError.require(serviceID == next.serviceID && subject == next.subject, .staleSnapshot)
            let type = Address.service(subject.keys.type)
            let curves = Address.registry(subject.keys.userCurves)
            let replaced = Set(next.fields.lazy.filter { $0.ownership.value != nil }.map(\.address))
            let indices = chain(fields.lazy.filter { !replaced.contains($0.address) }, next.fields).map(\.address).filter { $0 != type && $0 != curves }
            let combined = ([curves] + indices + [type]).uniqued().compactMap { address in
                let earlier = fields.first { $0.address == address }
                let later = next.fields.first { $0.address == address }
                return earlier?.followed(by: later, effective: next.effective) ?? later
            }
            return Self(serviceID: serviceID, subject: subject, fields: combined, effective: next.effective, selector: next.selector)
        }
    }

    public struct Probe: Codable, Equatable, Sendable {
        public let serviceID: UInt64
        public let subject: Subject
        public let axis: WheelEvent.Axis
        public let fields: [Update.Field]
        public let rollback: [Update.Field]
        public let algorithm: Snapshot.Algorithm?
        public let confirmation: Bool?
        public let failure: PointerError?
        public let restorationFailure: PointerError?

        public var isConfirmed: Bool { confirmation == true && failure == nil }

        public var isRestored: Bool {
            restorationFailure == nil && !fields.isEmpty
                && fields.allSatisfy { field in
                    rollback.contains { step in step.address == field.address && (step.observed == field.original || step.observed.value.map(field.original.matches) == true) }
                }
        }
    }

    struct Port {
        var isCancelled: () -> Bool = { Task.isCancelled }
        let read: (Address) -> Observation
        let write: (Address, Value) -> Update.Attempt
        var observe: ((UInt64, Subject) throws(PointerError) -> Snapshot)?

        func snapshot(_ id: UInt64, _ subject: Subject) throws(PointerError) -> Snapshot { try observe?(id, subject) ?? Snapshot(serviceID: id, subject: subject, reading: read) }

        fileprivate func result(_ id: UInt64, _ subject: Subject, selector: Observation, fields: [Update.Step]) -> Update {
            let effective = withTaskCancellationShield { Result { () throws(PointerError) in try snapshot(id, subject) } }
            let readings = fields.map { step in
                let observed = effective.success?.reading(step.address) ?? .unavailable(effective.failure)
                let installed = step.encoded.flatMap { value in step.attempt.isAccepted && !step.original.matches(value) ? value : nil }
                let claim = installed.map { value in Update.Ownership.installed(value) } ?? .untouched
                return Update.Field(
                    address: step.address, original: step.original, encoded: step.encoded, attempt: step.attempt, observed: observed,
                    ownership: observed == step.original ? claim : claim.observing(observed))
            }
            return Update(serviceID: id, subject: subject, fields: readings, effective: effective, selector: selector)
        }
    }

    // --- [MEASUREMENT]

    func probe(_ subject: Subject, along axis: WheelEvent.Axis, index: Double?, curve: ParametricCurve?, through port: Port) throws(PointerError) -> Probe {
        let before = try port.snapshot(serviceID, subject)
        let selected = try PointerError.require(index ?? before.index, or: .unresolvedDestination(subject))
        let parameters = try curve.map { curve throws(PointerError) in try curve.encoded() }
        let change = Change(index: index, curves: parameters.map { .interpolated([.init(index: selected, parameters: $0)]) })
        try PointerError.checkCancellation()
        let update = try apply(change, replacing: before, through: port)
        let restored = Result { () throws(PointerError) in try restore(update, through: port) }
        let algorithm = update.effective.success?.diagnostic(along: axis)?.algorithm
        let confirmation = Result { () throws(PointerError) -> Bool? in
            let snapshot = try update.confirmed
            let expected = parameters.map { _ in Snapshot.Algorithm.parametric } ?? algorithm
            return try expected.flatMap { mode throws(PointerError) in try snapshot.confirms(mode, at: selected, along: axis, parameters: parameters) }
        }
        return Probe(
            serviceID: serviceID, subject: subject, axis: axis, fields: update.fields, rollback: restored.success?.fields ?? [], algorithm: algorithm, confirmation: confirmation.success ?? nil,
            failure: confirmation.failure, restorationFailure: PointerError.failure { () throws(PointerError) in _ = try restored.get().confirmed })
    }

    // --- [APPLICATION]

    func apply(_ change: Change, replacing snapshot: Snapshot, through port: Port) throws(PointerError) -> Update {
        try PointerError.require(snapshot.serviceID == serviceID, .staleSnapshot)
        let subject = snapshot.subject
        let selector = Address.service(subject.keys.type)
        let registry = Address.registry(subject.keys.userCurves)
        let requested = change.destination.map { subject[$0] }
        let destination = snapshot.selection?.key ?? snapshot.destination
        let selected = requested ?? destination.flatMap { name in Destination.allCases.contains { subject[$0] == name } ? name : nil }
        let curves = try change.curves.map { curves throws(PointerError) in
            try Value.curves(curves.rows(for: subject, destination: change.destination ?? Destination.allCases.first { subject[$0] == destination } ?? .shared))
        }
        let index = try change.index.map { index throws(PointerError) -> (address: Address, value: Value) in
            let key = try PointerError.require(selected, or: .unresolvedDestination(subject))
            return (.service(key), .integer(Int64(try PointerError.require(index.fixedPointWord, or: .unrepresentable(index)))))
        }
        let settings = try change.settings(for: subject)
        let type = requested.map { (address: selector, value: Value.string($0)) }
        let service = [index, type].compactMap(\.self)
        let changesCurves = curves.map { !snapshot.registryCurves.matches($0) } ?? false
        let changesTables = (change.algorithm != nil || change.table != nil || !change.scrollTables.isEmpty) && settings.contains { !snapshot.reading($0.address).matches($0.value) }
        let needsReload = (changesCurves || changesTables) && service.allSatisfy { snapshot.reading($0.address).matches($0.value) }
        let trigger = try needsReload && service.isEmpty ? snapshot.reload() : nil
        let writes = [curves.map { (address: registry, value: $0) }].compactMap(\.self) + settings + [index, type, trigger].compactMap(\.self)
        let reload = needsReload ? (service.first ?? trigger)?.address : nil
        let dependencies = [selector, selected.map(Address.service)].compactMap(\.self)
        let targets = writes.map(\.address)
        let context = (targets + dependencies).uniqued().compactMap { address -> (Address, Observation)? in
            let original = snapshot.reading(address)
            return original == .unavailable(nil) && !targets.contains(address) ? nil : (address, original)
        }
        func submit(after prior: Update.Attempt, at position: Int) -> Update.Attempt {
            let write = writes[position]
            let failure = position == writes.startIndex ? nil : prior.failure(at: writes[position - 1].address)
            switch failure {
            case let error?: return .skipped(error)
            case nil where write.address != reload && snapshot.reading(write.address).matches(write.value): return .unchanged
            case nil where port.isCancelled(): return .skipped(.cancelled)
            case nil:
                let obstacle = context.firstNonNil { address, original -> PointerError? in
                    let earlier = writes[..<position].first { $0.address == address }
                    let expected = earlier.map { original.matches($0.value) ? original : .value($0.value) } ?? original
                    return port.read(address).failure(at: address, expecting: expected)
                }
                return obstacle.map(Update.Attempt.skipped) ?? port.write(write.address, write.value)
            }
        }
        let attempts = writes.indices.reductions(Update.Attempt.unchanged, submit)
        let fields = zip(writes, attempts.dropFirst()).map { write, attempt in Update.Step(address: write.address, original: snapshot.reading(write.address), encoded: write.value, attempt: attempt) }
        try fields.first { $0.attempt != .unchanged }?.attempt.skipped?.raise()
        let selectedType = fields.first { $0.address == selector && $0.attempt.isAccepted }?.encoded.map(Observation.value)
        return port.result(serviceID, subject, selector: selectedType ?? snapshot.reading(selector), fields: fields)
    }

    // --- [RESTORATION]

    func restore(_ update: Update, through port: Port) throws(PointerError) -> Update {
        try PointerError.require(update.serviceID == serviceID, .staleSnapshot)
        return withTaskCancellationShield {
            let selector = Address.service(update.subject.keys.type)
            let registry = Address.registry(update.subject.keys.userCurves)
            let keys = update.subject.keys
            let transfer: Set<Address> = Set([registry, .service(keys.algorithm), .service(keys.table)] + WheelEvent.Axis.allCases.map { Address.service($0.keys.table) })
            let indices = Set(Destination.allCases.map { Address.service(update.subject[$0]) })
            let fields = update.fields.reversed().map { $0.restore(registry: registry, through: port) }
            let type = fields.first { $0.address == selector }
            let selectorFailure = type?.attempt.failure(at: selector)
            let expected = selectorFailure == nil ? type?.encoded.map(Observation.value) ?? update.selector : update.selector
            let restored = fields.filter { transfer.contains($0.address) && $0.attempt.isAccepted }
            let reload = restored.first.map { _ in
                let speeds = fields.filter { indices.contains($0.address) && $0.attempt.failure(at: $0.address) == nil }
                let index = speeds.first { $0.attempt.isAccepted } ?? speeds.first
                let useSelector = type?.attempt.isAccepted == true || (index?.attempt.isAccepted != true && expected.value?.string != nil && selectorFailure == nil)
                let address = useSelector ? selector : index?.address ?? selector
                let current = address == selector ? expected : index?.encoded.map(Observation.value) ?? .unavailable(nil)
                let obstacle =
                    (address == selector ? selectorFailure : nil) ?? restored.firstNonNil { step in port.read(step.address).failure(at: step.address, expecting: step.encoded.map(Observation.value)) }
                    ?? port.read(address).failure(at: address, expecting: current)
                let attempt = obstacle.map(Update.Attempt.skipped) ?? current.value.map { port.write(address, $0) } ?? .skipped(.unrestorable(address))
                return Update.Step(address: address, original: current, encoded: current.value, attempt: attempt)
            }
            return port.result(serviceID, update.subject, selector: expected, fields: fields + [reload].compactMap(\.self))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerFilter.Update {
    func requiresRestore(before next: PointerFilter.Change) throws(PointerError) -> Bool {
        let targets = try next.settings(for: subject).map(\.address)
        let speeds = PointerFilter.Destination.allCases.map { PointerFilter.Address.service(subject[$0]) }
        let keys = subject.keys
        return fields.contains { field in
            switch field.address {
            case _ where field.ownership.value == nil: false
            case .registry(keys.userCurves): next.curves == nil
            case .service(keys.type): next.destination == nil
            case _ where speeds.contains(field.address): next.index == nil
            default: !targets.contains(field.address)
            }
        }
    }

    public func confirm(_ change: PointerFilter.Change) throws(PointerError) -> PointerFilter.Snapshot {
        let result = try confirmed
        switch (change.index, change.curves, change.usesLinearScaling) {
        case (nil, nil, nil) where change.algorithm == nil && change.table == nil && change.scrollTables.isEmpty: return result
        default:
            let address = try PointerError.require(fields.first?.address, or: .unresolvedDestination(subject))
            let index = try PointerError.require(change.index ?? result.index, or: .unresolvedDestination(subject))
            let axes: [WheelEvent.Axis] = subject == .tracking ? [.vertical] : WheelEvent.Axis.allCases.filter { axis in result.diagnostic(along: axis)?.acceleratorName != nil }
            try PointerError.require(!axes.isEmpty && change.scrollTables.keys.allSatisfy(axes.contains), .unconfirmed(address))
            let isLinear = change.usesLinearScaling == true
            let rows = isLinear ? [] : change.curves?.rows(for: subject, destination: change.destination ?? .shared) ?? []
            let parameters = try rows.isEmpty ? nil : ParametricCurve(interpolating: rows, at: index)
            _ = try axes.mapCollectingErrors { axis throws(PointerError) in
                let source = try subject == .tracking ? result.pointerTransfer(systemIndex: index)?.curve.source : result.wheelTransfer(along: axis, systemIndex: index)?.curve.source
                let algorithm: PointerFilter.Snapshot.Algorithm =
                    switch (source, parameters) {
                    case (_, nil) where isLinear: .linear
                    case (_, .some), (.parametric, nil): .parametric
                    case (.table, nil): .table
                    case (nil, nil): throw PointerError.unconfirmed(address)
                    }
                let mismatch: PointerError? =
                    switch (change.scrollTables[axis] ?? change.table, source) {
                    case (let expected?, .table(let actual, _)?): expected == actual ? nil : .refused(address)
                    case (.some, .parametric), (.some, nil): .unconfirmed(address)
                    case (nil, _): nil
                    }
                try mismatch?.raise()
                let match = try result.confirms(algorithm, at: index, along: axis, parameters: parameters)
                try PointerError.require(match == true, match == nil ? .unconfirmed(address) : .refused(address))
            }
            return result
        }
    }
}

extension PointerFilter.Change {
    fileprivate func settings(for subject: PointerFilter.Subject) throws(PointerError) -> [(address: PointerFilter.Address, value: PointerFilter.Value)] {
        func fixed(_ value: Double) throws(PointerError) -> PointerFilter.Value { .integer(Int64(try PointerError.require(value.fixedPointWord, or: .unrepresentable(value)))) }
        try PointerError.require(subject == .tracking || usesLinearScaling == nil && multiplier == nil && buttonMode == nil && minimum == nil, .unresolvedDestination(subject))
        try PointerError.require(subject == .scrolling || scrollTables.isEmpty && scrollResolutions.isEmpty, .unresolvedDestination(subject))
        let rate = try reportRate.map { rate throws(PointerError) -> PointerFilter.Value in
            try Range.positive.check(rate)
            return try subject == .scrolling ? fixed(rate) : .integer(PointerError.require(Int64(exactly: rate), or: .unrepresentable(rate)))
        }
        let hasTable = table != nil || !scrollTables.isEmpty
        let selector = algorithm ?? (hasTable ? .table : nil)
        try PointerError.require(!hasTable || selector == .table && curves == nil && usesLinearScaling != true, .unsupportedDomain)
        let values: [(String, PointerFilter.Value)?] = [
            table.map { (subject.keys.table, .data($0.data)) }, rate.map { (subject.keys.reportRate, $0) },
            try minimum.map { value throws(PointerError) in (kIOHIDPointerAccelerationMinimumKey, try fixed(value)) },
            try resolution.map { value throws(PointerError) in (subject.keys.resolution, try fixed(value)) },
            try multiplier.map { value throws(PointerError) in (kIOHIDPointerAccelerationMultiplierKey, try fixed(value)) },
            usesLinearScaling.map { isLinear in (kIOHIDUseLinearScalingMouseAccelerationKey, .integer(isLinear ? 1 : 0)) }, buttonMode.map { mode in (kIOHIDPointerButtonModeKey, .integer(mode.word)) }
        ]
        let axes = try WheelEvent.Axis.allCases.map { axis throws(PointerError) -> [(String, PointerFilter.Value)?] in
            [scrollTables[axis].map { (axis.keys.table, .data($0.data)) }, try scrollResolutions[axis].map { value throws(PointerError) in (axis.keys.resolution, try fixed(value)) }]
        }
        let selection = selector.map { (subject.keys.algorithm, PointerFilter.Value.integer($0.word)) }
        return (values + Array(axes.joined()) + [selection]).compactMap { entry in entry.map { key, value in (.service(key), value) } }
    }
}

extension PointerFilter.Snapshot {
    fileprivate func reload() throws(PointerError) -> (address: PointerFilter.Address, value: PointerFilter.Value) {
        switch destination {
        case let name?: return (.service(subject.keys.type), .string(name))
        case nil:
            let selected = try PointerError.require(selection, or: .unresolvedDestination(subject))
            let address = PointerFilter.Address.service(selected.key)
            return try (address, PointerError.require(reading(address).value, or: .unresolvedDestination(subject)))
        }
    }
}

extension PointerFilter.Observation {
    fileprivate func failure(at address: PointerFilter.Address, expecting expected: Self? = nil) -> PointerError? {
        switch (self, expected) {
        case (.unavailable(let error), _), (_, .unavailable(let error)?): error ?? .unconfirmed(address)
        case (.malformed, _), (_, .malformed?): .unconfirmed(address)
        case (_, .value(let value)?): matches(value) ? nil : .conflict(address)
        default: expected == nil || self == expected ? nil : .conflict(address)
        }
    }

    fileprivate func matches(_ value: PointerFilter.Value) -> Bool { self == .value(value) || self == .absent && value == .array([]) }
}

extension PointerFilter.Value {
    fileprivate static func curves(_ curves: [(index: Double, parameters: ParametricCurve)]) throws(PointerError) -> Self {
        let words = try curves.map { curve throws(PointerError) in try PointerError.require(curve.index.fixedPointWord, or: .unrepresentable(curve.index)) }
        let misplaced = words.indices.dropFirst().first { row in words[row] <= words[row - 1] }
        try PointerError.require(misplaced == nil, .malformedCurve(row: misplaced, nil))
        return .array(
            try zip(words, curves).map { word, curve throws(PointerError) in
                let terms = try curve.parameters.encodedWords()
                let gains = ParametricCurve.Term.allCases.map { term in (term.keys.property, Self.integer(Int64(terms[term.rawValue]))) }
                return .dictionary(Dictionary(uniqueKeysWithValues: gains + [(kHIDAccelIndexKey, .integer(Int64(word)))]))
            })
    }
}
