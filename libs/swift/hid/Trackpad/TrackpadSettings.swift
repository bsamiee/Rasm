private import Algorithms
public import CasePaths
private import Concurrency
private import Encoding
public import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct TrackpadSettings: Codable, Equatable, Sendable {
    public enum Click: String, CaseIterable, Codable, Hashable, Sendable {
        case light
        case medium
        case firm

        public var title: LocalizedStringResource {
            switch self {
            case .light: "Light"
            case .medium: "Medium"
            case .firm: "Firm"
            }
        }

        var driverLevel: Int { Self.allCases.firstIndex(of: self) ?? Self.allCases.startIndex }

        init?(driverLevel: Int) {
            switch Self.allCases.first(where: { level in level.driverLevel == driverLevel }) {
            case let level?: self = level
            case nil: return nil
            }
        }
    }

    public enum Dragging: String, CaseIterable, Codable, Hashable, Sendable {
        case off
        case withoutDragLock
        case withDragLock
        case threeFingerDrag

        var switches: (drags: Bool, locks: Bool, usesThreeFingers: Bool) {
            switch self {
            case .off: (false, false, false)
            case .withoutDragLock: (true, false, false)
            case .withDragLock: (true, true, false)
            case .threeFingerDrag: (false, false, true)
            }
        }

        public var requiresTap: Bool { switches.drags }

        public var title: LocalizedStringResource {
            switch self {
            case .off: "Hold the click"
            case .withoutDragLock: "Double tap"
            case .withDragLock: "Double tap with lock"
            case .threeFingerDrag: "Three fingers"
            }
        }
    }

    public var click: Click?
    public var secondClick: Click?
    public var usesForceClick: Bool?
    public var actuatesDetents: Bool?
    public var usesTapToClick: Bool?
    public var dragging: Dragging?
    public var usesSilentClick: Bool?
    public var usesMomentumScroll: Bool?
    public var isIgnoredWithMouse: Bool?

    public func merging(_ base: Self) -> Self {
        Self(
            click: click ?? base.click, secondClick: secondClick ?? base.secondClick, usesForceClick: usesForceClick ?? base.usesForceClick, actuatesDetents: actuatesDetents ?? base.actuatesDetents,
            usesTapToClick: usesTapToClick ?? base.usesTapToClick, dragging: dragging ?? base.dragging, usesSilentClick: usesSilentClick ?? base.usesSilentClick,
            usesMomentumScroll: usesMomentumScroll ?? base.usesMomentumScroll, isIgnoredWithMouse: isIgnoredWithMouse ?? base.isIgnoredWithMouse)
    }

    // --- [OBSERVATION]

    public enum Domain: String, CaseIterable, Codable, Hashable, Sendable {
        case trackpad = "com.apple.AppleMultitouchTrackpad"
        case bluetooth = "com.apple.driver.AppleBluetoothMultitouch.trackpad"
    }

    public enum Store: CaseIterable, Sendable {
        case sharedDriver
        case preferences
        case currentHost

        var keys: [Key] { self == .currentHost ? Key.mirrors : Key.controls }
    }

    public enum Key: String, CaseIterable, Sendable {
        case firstClickThreshold = "FirstClickThreshold"
        case secondClickThreshold = "SecondClickThreshold"
        case forceSuppressed = "ForceSuppressed"
        case actuateDetents = "ActuateDetents"
        case actuationStrength = "ActuationStrength"
        case clicking = "Clicking"
        case dragging = "Dragging"
        case dragLock = "DragLock"
        case threeFingerDrag = "TrackpadThreeFingerDrag"
        case momentumScroll = "TrackpadMomentumScroll"
        case usbMouseStopsTrackpad = "USBMouseStopsTrackpad"
        case tapBehavior = "com.apple.mouse.tapBehavior"
        case threeFingerDragGesture = "com.apple.trackpad.threeFingerDragGesture"
        case momentumScrollGesture = "com.apple.trackpad.momentumScroll"

        fileprivate static let mirrors: [Self] = [.tapBehavior, .threeFingerDragGesture, .momentumScrollGesture]
        fileprivate static let controls = allCases.filter { !mirrors.contains($0) }

        fileprivate var record: (control: Self, writesInteger: Bool, isCoupled: Bool, isSupported: (Snapshot) -> Bool) {
            switch self {
            case .firstClickThreshold, .secondClickThreshold: (.firstClickThreshold, true, true, { snapshot in snapshot.device.supportsForce })
            case .forceSuppressed, .actuateDetents: (.forceSuppressed, false, true, { snapshot in snapshot.device.supportsForce })
            case .actuationStrength: (.actuationStrength, true, false, { snapshot in snapshot.device.supportsSilentClick == true })
            case .usbMouseStopsTrackpad: (.usbMouseStopsTrackpad, true, false, { snapshot in snapshot.supportsMouseExclusion })
            case .momentumScroll, .momentumScrollGesture: (.momentumScroll, false, false, { snapshot in snapshot.supportsMomentumScroll == true })
            case .clicking, .dragging, .dragLock, .threeFingerDrag, .tapBehavior, .threeFingerDragGesture: (.clicking, false, false, { _ in true })
            }
        }

        fileprivate var control: Self { record.control }
    }

    @MemberwiseInit(.public) public struct Address: Hashable, Sendable {
        public let store: Store
        public let key: Key

        fileprivate static let all = Store.allCases.flatMap { store in store.keys.map { Self(store: store, key: $0) } }
        private static let groups = Dictionary(grouping: all, by: \.key.control)
        fileprivate var context: [Self] { Self.groups[key.control, default: []] }
        fileprivate var related: [Self] { context.filter { $0.store == store } }
    }

    @CasePathable @dynamicMemberLookup public enum Observation: Equatable, Sendable {
        case boolean(Bool)
        case integer(Int)
        case absent
        case malformed
        case unavailable

        var isOn: Bool? {
            switch self {
            case .boolean(let value): value
            case .integer(0): false
            case .integer(1): true
            default: nil
            }
        }

        fileprivate var isUnreadable: Bool { self == .unavailable || self == .malformed }

        func difference(from expected: Self, at address: Address, replacing original: Self? = nil) -> TrackpadError? {
            switch self {
            case _ where isUnreadable || expected.isUnreadable: .unconfirmed(address)
            case expected: nil
            case _ where self == original: .refused(address)
            default: .conflict(address)
            }
        }

        func encoded(for address: Address) -> Self {
            switch (address.store, self.isOn, address.key.record.control) {
            case (.sharedDriver, _?, .firstClickThreshold), (.preferences, _, _), (.currentHost, _, _), (.sharedDriver, nil, _): self
            case (.sharedDriver, let isOn?, let control): control.record.writesInteger ? .integer(isOn ? 1 : 0) : .boolean(isOn)
            }
        }
    }

    public struct Snapshot: Equatable, Sendable {
        public let device: MultitouchDevice
        public let domain: Domain
        public let supportsMomentumScroll: Bool?
        public let supportsThreeFingerDrag: Bool?
        public let canDisable: Bool?
        public let forced: Set<Key>
        let observations: [Address: Observation]

        public var driver: TrackpadSettings { settings(in: .sharedDriver) }
        public var preferences: TrackpadSettings { settings(in: .preferences) }
        subscript(store: Store, key: Key) -> Observation { self[Address(store: store, key: key)] }
        public subscript(address: Address) -> Observation { observations[address] ?? .unavailable }

        public var supportsMouseExclusion: Bool { device.isBuiltIn && domain == .trackpad && (canDisable ?? (self[.sharedDriver, .usbMouseStopsTrackpad].isOn != nil)) }

        fileprivate func drag(in store: Store) -> Dragging? {
            let observed = self[store, .threeFingerDrag]
            let three = observed == .absent && supportsThreeFingerDrag == false ? false : observed.isOn
            return Dragging.allCases.first { choice in
                choice.switches.drags == self[store, .dragging].isOn && choice.switches.locks == self[store, .dragLock].isOn && choice.switches.usesThreeFingers == three
            }
        }

        fileprivate func matches(_ other: Self) -> Bool {
            device.id != 0 && device.id == other.device.id && device.registryID.map { $0 != 0 && $0 == other.device.registryID } == true && domain == other.domain
        }

        private func supports(_ key: Key) -> Bool { key.record.isSupported(self) }

        fileprivate func obstacle(at address: Address) -> TrackpadError? {
            switch self[address] {
            case _ where !supports(address.key): .unsupportedSetting(address.key.control)
            case .unavailable: .unconfirmed(address)
            case .malformed: .unrestorable(address)
            case .absent where address.store == .sharedDriver: .unrestorable(address)
            case .boolean where address.store == .sharedDriver && address.key.control == .firstClickThreshold: .unrestorable(address)
            default: address.store == .preferences && forced.contains(address.key) ? .forced(address.key) : nil
            }
        }

        private func settings(in store: Store) -> TrackpadSettings {
            let first = self[store, .firstClickThreshold].integer
            let second = self[store, .secondClickThreshold].integer
            let force = self[store, .forceSuppressed].isOn.map(!)
            let detents = self[store, .actuateDetents].isOn
            let tapping = self[store, .clicking].isOn
            let dragging = drag(in: store).flatMap { choice in choice.requiresTap && tapping != true || choice == .threeFingerDrag && supportsThreeFingerDrag != true ? nil : choice }
            let (click, secondClick) = (first.flatMap(Click.init(driverLevel:)), second.flatMap(Click.init(driverLevel:)))
            return TrackpadSettings(
                click: supports(.firstClickThreshold) ? click : nil, secondClick: supports(.secondClickThreshold) && secondClick != click ? secondClick : nil,
                usesForceClick: supports(.forceSuppressed) ? force : nil, actuatesDetents: supports(.actuateDetents) ? detents : nil, usesTapToClick: tapping, dragging: dragging,
                usesSilentClick: supports(.actuationStrength) ? self[store, .actuationStrength].isOn.map(!) : nil,
                usesMomentumScroll: supports(.momentumScroll) ? self[store, .momentumScroll].isOn : nil, isIgnoredWithMouse: supportsMouseExclusion ? self[store, .usbMouseStopsTrackpad].isOn : nil)
        }
    }

    // --- [UPDATES]

    public struct Update: Equatable, Sendable {
        @CasePathable @dynamicMemberLookup public enum Attempt: Equatable, Sendable {
            case unchanged
            case interrupted
            case skipped(TrackpadError)
            case submitted(TrackpadError?)
            case failed(TrackpadError)

            public var wasSubmitted: Bool { self.is(\.submitted) || self.is(\.failed) }
            public var failure: TrackpadError? {
                switch self {
                case .submitted(let error): error
                case .skipped(let error), .failed(let error): error
                case .unchanged, .interrupted: nil
                }
            }
            fileprivate var wasAccepted: Bool { self.is(\.submitted) && failure?.is(\.synchronizationFailed) != true }
        }

        public struct Field: Equatable, Sendable {
            public let original: Observation
            public let requested: Observation
            public let attempt: Attempt
            public let observed: Observation

            fileprivate func mismatch(at address: Address) -> TrackpadError? {
                switch attempt {
                case .skipped, .interrupted, .failed: nil
                case .unchanged, .submitted: observed.difference(from: requested, at: address, replacing: original)
                }
            }

            fileprivate func pending(restoring held: Replacement?) -> Replacement? {
                switch (held, attempt) {
                case (_, .unchanged): return nil
                case (let claim?, _): return claim.observing(observed)
                case (nil, _) where attempt.wasSubmitted && original != requested:
                    let claim = Replacement(original: original, lastConfirmed: original, unconfirmed: requested)
                    return attempt.wasAccepted && observed == original ? claim : claim.observing(observed)
                default: return nil
                }
            }
        }

        public struct Replacement: Equatable, Sendable {
            public let original: Observation
            public let lastConfirmed: Observation
            public let unconfirmed: Observation?

            fileprivate func holds(_ value: Observation) -> Bool { value == lastConfirmed || value == unconfirmed }

            fileprivate func observing(_ value: Observation) -> Self? {
                switch value {
                case _ where value.isUnreadable: self
                case _ where value != original && holds(value): Self(original: original, lastConfirmed: value, unconfirmed: nil)
                default: nil
                }
            }
        }

        public let previous: Snapshot
        public let effective: Result<Snapshot, TrackpadError>
        public let fields: [Address: Field]
        public let pending: [Address: Replacement]
        public let failure: TrackpadError?

        private func divergence(at address: Address, in current: Snapshot) -> TrackpadError? {
            let value = current[address]
            let observed = effective.success?[address] ?? .unavailable
            return switch pending[address] {
            case let claim? where claim.holds(value) || value == claim.original: nil
            case let claim?: value.difference(from: claim.lastConfirmed, at: address)
            case nil: value.difference(from: observed.isUnreadable ? previous[address] : observed, at: address)
            }
        }

        fileprivate func obstacle(at address: Address, in current: Snapshot) -> TrackpadError? {
            let related = address.related
            let changes = related.compactMap { divergence(at: $0, in: current) }
            return changes.first { $0.is(\.conflict) } ?? changes.first ?? related.firstNonNil { pending[$0] == nil ? nil : current.obstacle(at: $0) }
        }

        public func isIntact(in snapshot: Snapshot) -> Bool { pending.allSatisfy { address, claim in claim.holds(snapshot[address]) } }

        public func requiresRestore(before change: TrackpadSettings) throws(TrackpadError) -> Bool {
            switch effective {
            case _ where pending.isEmpty: return false
            case .success(let current) where failure == nil:
                let requests = try change.replacements(in: current)
                return pending.keys.contains { requests[$0] == nil }
            default: return true
            }
        }

        public func coalescing(_ next: Self) throws(TrackpadError) -> Self {
            try TrackpadError.require(previous.matches(next.previous), .staleSnapshot)
            func displaced(_ address: Address) -> Bool {
                next.failure?.errors.contains(.conflict(address)) == true || divergence(at: address, in: next.previous)?.is(\.conflict) == true
                    || next.pending[address] == nil && next.effective.success.flatMap { divergence(at: address, in: $0) }?.is(\.conflict) == true
            }
            let retained = pending.compactMapKeyedValues { address, prior -> Replacement? in
                let before = address.related.contains(where: displaced) ? nil : prior.observing(next.previous[address])
                return next.pending[address] == nil ? before?.observing(next.effective.success?[address] ?? .unavailable) : before
            }
            let combined = retained.merging(next.pending) { prior, latest in Replacement(original: prior.original, lastConfirmed: latest.lastConfirmed, unconfirmed: latest.unconfirmed) }
            let remaining = combined.filter { $0.value.unconfirmed != nil || $0.value.original != $0.value.lastConfirmed }
            return Self(previous: previous, effective: next.effective, fields: next.fields, pending: remaining, failure: next.failure)
        }
    }

    struct Port {
        let read: () throws(TrackpadError) -> Snapshot
        let write: (Store, [Key: Observation], [(address: Address, expected: Observation, original: Observation)]) -> Update.Attempt
        let notify: (Domain, Set<Address>) -> Void

        func apply(_ change: TrackpadSettings, replacing snapshot: Snapshot) throws(TrackpadError) -> Update {
            try TrackpadError.checkCancellation()
            let current = try read(matching: snapshot)
            let requests = try change.replacements(in: current)
            let controls = Set(requests.keys.map(\.key.control))
            try Address.all.lazy.filter { requests[$0] != nil }.firstNonNil { current.obstacle(at: $0) }?.raise()
            try Address.all.lazy.filter { controls.contains($0.key.control) }.firstNonNil { current[$0].difference(from: snapshot[$0], at: $0) }?.raise()
            return submit(requests, to: current)
        }

        func restore(_ update: Update) throws(TrackpadError) -> Update {
            try withTaskCancellationShield { () throws(TrackpadError) in
                let current = try read(matching: update.previous)
                return submit(update.pending.mapValues(\.original), to: current, restoring: update)
            }
        }

        private func read(matching snapshot: Snapshot) throws(TrackpadError) -> Snapshot {
            let current = try read()
            try TrackpadError.require(current.matches(snapshot), .staleSnapshot)
            return current
        }

        private func submit(_ requests: [Address: Observation], to snapshot: Snapshot, restoring prior: Update? = nil) -> Update {
            let order = prior == nil ? Address.all : Array(Address.all.reversed())
            let targets = order.filter { requests[$0] != nil }
            let skipped = requests.compactMapKeyedValues { address, requested -> Update.Attempt? in
                let coupled = address.key.record.isCoupled
                let paired = prior == nil && coupled && address.related.contains { snapshot[$0] != requests[$0] }
                return !paired && snapshot[address] == requested ? .unchanged : prior?.obstacle(at: address, in: snapshot).map(Update.Attempt.skipped)
            }
            let batches = targets.filter { skipped[$0] == nil }.chunked(on: \.store)
            let outcomes = batches.reductions(Update.Attempt.unchanged) { last, batch in
                switch prior {
                case nil where last != .unchanged && !last.wasAccepted: return .interrupted
                case nil where Task.isCancelled: return .skipped(.cancelled)
                default:
                    let (store, addresses) = batch
                    let values = Dictionary(uniqueKeysWithValues: addresses.compactMap { address in requests[address].map { (address.key, $0) } })
                    let earlier = Store.allCases.prefix { $0 != store }
                    let context = addresses.flatMap { prior == nil ? $0.context : $0.related }.uniqued()
                    let expected = context.map { address in
                        let original = snapshot[address]
                        return (address: address, expected: earlier.contains(address.store) ? requests[address] ?? original : original, original: original)
                    }
                    return write(store, values, expected)
                }
            }.dropFirst()
            let submitted = zip(batches, outcomes).flatMap { batch, attempt in batch.1.map { ($0, attempt) } }
            let attempts = skipped.merging(submitted) { _, attempt in attempt }
            let changed = Set(submitted.compactMap { address, attempt in attempt.wasAccepted && snapshot[address] != requests[address] ? address : nil })
            let effective: Result<Snapshot, TrackpadError> = withTaskCancellationShield {
                notify(snapshot.domain, changed)
                return submitted.isEmpty ? .success(snapshot) : Result { () throws(TrackpadError) in try read(matching: snapshot) }
            }
            let fields = requests.mapKeyedValues { address, requested in
                Update.Field(original: snapshot[address], requested: requested, attempt: attempts[address] ?? .interrupted, observed: effective.success?[address] ?? .unavailable)
            }
            let errors = targets.map { skipped[$0]?.failure } + outcomes.map(\.failure) + [effective.failure]
            let mismatches: [TrackpadError?] =
                effective.success.map { live in
                    let dependencies = Set(changed.flatMap(\.related))
                    return order.map { address -> TrackpadError? in
                        switch fields[address] {
                        case let field?: field.mismatch(at: address)
                        case nil where dependencies.contains(address): live[address].difference(from: snapshot[address], at: address)
                        case nil: nil
                        }
                    }
                } ?? []
            let failure = TrackpadError(Array((errors + mismatches).uniqued()))
            let conflicts = Set<Address>(failure?.errors.compactMap { $0[case: \.conflict] } ?? [])
            let pending = fields.compactMapKeyedValues { address, field -> Update.Replacement? in
                conflicts.isEmpty || conflicts.isDisjoint(with: address.related) ? field.pending(restoring: prior?.pending[address]) : nil
            }
            return Update(previous: snapshot, effective: effective, fields: fields, pending: pending, failure: failure)
        }
    }

    // --- [REPLACEMENT]

    private enum Tap: Int { case off, click, drag, lock }

    private func tap(in snapshot: Snapshot) throws(TrackpadError) -> Tap? {
        let choice = dragging ?? (usesTapToClick == true ? snapshot.drag(in: .sharedDriver) : nil)
        return switch (usesTapToClick, choice) {
        case (nil, nil): nil
        case (true, nil) where snapshot[.sharedDriver, .dragging].isOn == false && snapshot[.sharedDriver, .dragLock].isOn == false: .click
        case (false, .withoutDragLock), (false, .withDragLock), (true, nil): throw .incompatibleTapping
        case (_, .withoutDragLock): .drag
        case (_, .withDragLock): .lock
        case (false, _): .off
        default: try TrackpadError.require(usesTapToClick ?? snapshot[.sharedDriver, .clicking].isOn, or: .incompatibleTapping) ? .click : .off
        }
    }

    private func replacements(in snapshot: Snapshot) throws(TrackpadError) -> [Address: Observation] {
        try TrackpadError.require(dragging != .threeFingerDrag || snapshot.supportsThreeFingerDrag == true, .unsupportedSetting(.threeFingerDrag))
        let (first, second) = (click.map { Observation.integer($0.driverLevel) }, (secondClick ?? click).map { Observation.integer($0.driverLevel) })
        let tap = try tap(in: snapshot)
        let drag = dragging ?? (usesTapToClick == false ? .off : nil)
        let three = snapshot.supportsThreeFingerDrag == false ? nil : dragging.map { Observation.boolean($0.switches.usesThreeFingers) }
        let momentum = usesMomentumScroll.map(Observation.boolean)
        let settings: [Key: Observation?] = [
            .firstClickThreshold: first, .secondClickThreshold: second, .forceSuppressed: usesForceClick.map { .boolean(!$0) },
            .actuateDetents: (actuatesDetents ?? usesForceClick).map { .integer($0 ? 1 : 0) }, .actuationStrength: usesSilentClick.map { .integer($0 ? 0 : 1) },
            .usbMouseStopsTrackpad: isIgnoredWithMouse.map { .integer($0 ? 1 : 0) }, .clicking: (dragging?.requiresTap == true ? true : usesTapToClick).map(Observation.boolean),
            .dragging: drag.map { .boolean($0.requiresTap) }, .dragLock: drag.map { .boolean($0.switches.locks) }, .tapBehavior: tap.map { .integer($0.rawValue) }, .threeFingerDrag: three,
            .threeFingerDragGesture: three, .momentumScroll: momentum, .momentumScrollGesture: momentum
        ]
        return Dictionary(uniqueKeysWithValues: Address.all.compactMap { address in settings[address.key]?.map { (address, $0.encoded(for: address)) } })
    }
}
