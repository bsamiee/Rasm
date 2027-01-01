internal import Algorithms
public import CasePaths
internal import Encoding
internal import IOKit
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

extension PointerFilter {
    public struct Update: Equatable, Sendable {
        @CasePathable @dynamicMemberLookup public enum Attempt: Equatable, Sendable {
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

        fileprivate enum Ownership: Equatable, Sendable {
            case untouched
            case displaced
            case installed(Value, previous: Value? = nil)

            var value: Value? {
                switch self {
                case .installed(let value, _): value
                default: nil
                }
            }

            func observing(_ reading: Observation) -> Self {
                switch (self, reading) {
                case (_, .unavailable), (_, .malformed): self
                case (.installed(let value, _), _) where reading.matches(value): .installed(value)
                case (.installed(_, let prior?), _) where reading.matches(prior): .installed(prior)
                case (.installed, _): .displaced
                default: self
                }
            }
        }

        public struct Field: Equatable, Sendable {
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

            fileprivate func restore(registry: Address, through port: Port) -> (address: Address, original: Observation, encoded: Value?, attempt: Attempt) {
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
                return (address, current, value, attempt)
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

    struct Port {
        var isCancelled: () -> Bool = { Task.isCancelled }
        let read: (Address) -> Observation
        let write: (Address, Value) -> Update.Attempt
        let observe: (UInt64, Subject) throws(PointerError) -> Snapshot

        fileprivate func result(_ id: UInt64, _ subject: Subject, selector: Observation, fields: [(address: Address, original: Observation, encoded: Value?, attempt: Update.Attempt)]) -> Update {
            let effective: Result<Snapshot, PointerError> = withTaskCancellationShield { Result { () throws(PointerError) in try observe(id, subject) } }
            let readings = fields.map { address, original, encoded, attempt in
                let observed = effective.success?.reading(address) ?? .unavailable(effective.failure)
                let claim: Update.Ownership =
                    switch encoded {
                    case let value? where attempt.isAccepted && !original.matches(value): .installed(value)
                    default: .untouched
                    }
                return Update.Field(address: address, original: original, encoded: encoded, attempt: attempt, observed: observed, ownership: observed == original ? claim : claim.observing(observed))
            }
            return Update(serviceID: id, subject: subject, fields: readings, effective: effective, selector: selector)
        }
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
        let curves = try change.curves.map { curves throws(PointerError) in try Value.curves(curves) }
        let index = try change.index.map { index throws(PointerError) -> (address: Address, value: Value) in
            let key = try PointerError.require(selected, or: .unresolvedDestination(subject))
            return (.service(key), .integer(Int64(try PointerError.require(index.fixedPointWord, or: .unrepresentable(index)))))
        }
        let type = requested.map { (address: selector, value: Value.string($0)) }
        let service = [index, type].compactMap(\.self)
        let changesCurves = curves.map { !snapshot.registryCurves.matches($0) } ?? false
        let needsReload = changesCurves && service.allSatisfy { snapshot.reading($0.address).matches($0.value) }
        let trigger = try needsReload && service.isEmpty ? snapshot.reload() : nil
        let writes = [curves.map { (address: registry, value: $0) }, index, type, trigger].compactMap(\.self)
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
        let fields = zip(writes, attempts.dropFirst()).map { write, attempt in (address: write.address, original: snapshot.reading(write.address), encoded: Optional(write.value), attempt: attempt) }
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
            let ownsCurves = update.fields.contains { $0.address == registry && $0.ownership.value != nil }
            let fields = update.fields.reversed().map { $0.restore(registry: registry, through: port) }
            let type = fields.first { $0.address == selector }
            let selectorFailure = type?.attempt.failure(at: selector)
            let expected = selectorFailure == nil ? type?.encoded.map(Observation.value) ?? update.selector : update.selector
            let reload = fields.first { ownsCurves && $0.address == registry && $0.attempt.failure(at: registry) == nil }.map { curves in
                let indices = fields.filter { $0.address != registry && $0.address != selector && $0.attempt.failure(at: $0.address) == nil }
                let index = indices.first { $0.attempt.isAccepted } ?? indices.first
                let useSelector = type?.attempt.isAccepted == true || (index?.attempt.isAccepted != true && expected.value?.string != nil && selectorFailure == nil)
                let address = useSelector ? selector : index?.address ?? selector
                let current = address == selector ? expected : index?.encoded.map(Observation.value) ?? .unavailable(nil)
                let obstacle =
                    (address == selector ? selectorFailure : nil) ?? port.read(registry).failure(at: registry, expecting: curves.encoded.map(Observation.value))
                    ?? port.read(address).failure(at: address, expecting: current)
                let attempt = obstacle.map(Update.Attempt.skipped) ?? current.value.map { port.write(address, $0) } ?? .skipped(.unrestorable(address))
                return (address: address, original: current, encoded: current.value, attempt: attempt)
            }
            return port.result(serviceID, update.subject, selector: expected, fields: fields + [reload].compactMap(\.self))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerFilter.Port {
    init(
        isCancelled: @escaping () -> Bool = { Task.isCancelled }, read: @escaping (PointerFilter.Address) -> PointerFilter.Observation,
        write: @escaping (PointerFilter.Address, PointerFilter.Value) -> PointerFilter.Update.Attempt, observe: @escaping (PointerFilter.Address) -> PointerFilter.Observation
    ) { self.init(isCancelled: isCancelled, read: read, write: write, observe: { id, subject in .init(serviceID: id, subject: subject, reading: observe) }) }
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
                let gains = ParametricCurve.Term.allCases.map { term in (term.key, Self.integer(Int64(terms[term.rawValue]))) }
                return .dictionary(Dictionary(uniqueKeysWithValues: gains + [(kHIDAccelIndexKey, .integer(Int64(word)))]))
            })
    }
}
