private import Algorithms
private import Concurrency
private import CoreFoundation
private import Darwin
private import Encoding
private import Foundation
private import Host
private import IOKit
private import IOKit.hid
private import IOKit.hidsystem
private import MacOSSPI
public import Pointer
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension TrackpadSettings {
    fileprivate struct Attachment {
        private static let writes = Mutex(())
        private let handle: MTDevice
        private let device: MultitouchDevice
        private let domain: Domain
        private let entry: RegistryEntry

        init(_ target: MultitouchDevice) throws(TrackpadError) {
            let live = try MultitouchDevice.Handle(opening: target)
            handle = live.device
            entry = try TrackpadError.require(live.entry, or: .deviceNotFound(target.id))
            device = try TrackpadError.require(live.descriptor(), or: .deviceNotFound(target.id))
            try TrackpadError.require(device.id == target.id && device.registryID != nil, .deviceNotFound(target.id))
            domain = try TrackpadError.require(device.preferenceDomain, or: .missingPreferenceDomain)
        }

        var port: Port { Port(read: read, write: write, notify: TrackpadSettings.notify) }

        private var isAttached: Bool { entry.isAttached }

        private func forced(_ key: Key) -> Bool { CFPreferencesAppValueIsForced(key.rawValue as CFString, domain.rawValue as CFString) }

        private func preferences(in store: Store) -> (CFString, CFString)? {
            switch store {
            case .sharedDriver: nil
            case .preferences: (domain.rawValue as CFString, kCFPreferencesAnyHost)
            case .currentHost: (kCFPreferencesAnyApplication, kCFPreferencesCurrentHost)
            }
        }

        private func values(for keys: [Key], in store: Store) -> [String: Any]? {
            switch preferences(in: store) {
            case (let app, let host)?:
                CFPreferencesSynchronize(app, kCFPreferencesCurrentUser, host)
                    ? CFPreferencesCopyMultiple(keys.map(\.rawValue) as CFArray, app, kCFPreferencesCurrentUser, host) as? [String: Any] : nil
            case nil: entry[kMTDeviceMultitouchPreferencesKey] as? [String: Any]
            }
        }

        func read() throws(TrackpadError) -> Snapshot {
            defer { extendLifetime(handle) }
            let readings = Store.allCases.reversed().flatMap { store in
                let keys = store.keys
                let raw = values(for: keys, in: store)
                return keys.map { key in
                    let address = Address(store: store, key: key)
                    return (address, raw.map { Observation($0[key.rawValue]).encoded(for: address) } ?? .unavailable)
                }
            }
            let snapshot = Snapshot(
                device: device, domain: domain, supportsMomentumScroll: Observation(entry[Key.momentumScroll.rawValue]).isOn,
                supportsThreeFingerDrag: Observation(entry[Key.threeFingerDrag.rawValue]).isOn, canDisable: Observation(entry[kIOHIDPrimaryTrackpadCanBeDisabledKey]).isOn,
                forced: Set(Store.preferences.keys.filter(forced)), observations: Dictionary(uniqueKeysWithValues: readings))
            try TrackpadError.require(isAttached, .deviceNotFound(device.id))
            return snapshot
        }

        private func write(_ store: Store, _ changes: [Key: Observation], _ context: [(address: Address, expected: Observation, original: Observation)]) -> Update.Attempt {
            defer { extendLifetime(handle) }
            let values = Dictionary(uniqueKeysWithValues: changes.compactMap { key, value in value.number.map { (key.rawValue, $0) } })
            let groups = Dictionary(grouping: context, by: \.address.store)
            let order = Store.allCases.filter { $0 != store } + [store]
            func obstacle(in scope: Store) -> TrackpadError? {
                groups[scope].flatMap { group in
                    let keys = group.map(\.address.key)
                    let forced = scope == .preferences ? keys.first { changes[$0] != nil && forced($0) } : nil
                    return switch forced {
                    case let key?: .forced(key)
                    case nil:
                        switch self.values(for: keys, in: scope) {
                        case nil: scope == .sharedDriver ? .unavailable : .synchronizationFailed(scope)
                        case let raw?: group.firstNonNil { Observation(raw[$0.address.key.rawValue]).encoded(for: $0.address).difference(from: $0.expected, at: $0.address, replacing: $0.original) }
                        }
                    }
                }
            }
            func submit(_ commit: () -> Update.Attempt) -> Update.Attempt {
                Self.writes.withLock { _ in
                    let conflict = order.firstNonNil(obstacle(in:))
                    let unavailable: TrackpadError? = !isAttached ? .deviceNotFound(device.id) : Task.isCancelled ? .cancelled : nil
                    return (conflict ?? unavailable).map(Update.Attempt.skipped) ?? commit()
                }
            }
            switch preferences(in: store) {
            case (let app, let host)?:
                let removals = changes.compactMap { key, value in value == .absent ? key.rawValue : nil }
                return submit {
                    CFPreferencesSetMultiple(values as CFDictionary, removals as CFArray, app, kCFPreferencesCurrentUser, host)
                    return .submitted(CFPreferencesSynchronize(app, kCFPreferencesCurrentUser, host) ? nil : .synchronizationFailed(store))
                }
            case nil: return TrackpadSettings.push(values.mapValues(\.int64Value) as CFDictionary, submit: submit)
            }
        }
    }

    // --- [HOLDING]

    fileprivate struct Hold {
        let device: MultitouchDevice
        private var lease = SettingHold<Snapshot, TrackpadSettings, Update, TrackpadError>()

        init(_ device: MultitouchDevice) { self.device = device }

        mutating func receive(_ next: TrackpadSettings) throws(TrackpadError) -> HeldSettings<Snapshot> {
            let device = device
            let live = try device.readSettings()
            return try lease.receive(
                live, request: { _ in next == TrackpadSettings() ? nil : next }, intact: { $0.isIntact(in: $1) },
                restore: { update, next throws(TrackpadError) in
                    switch next {
                    case nil where update.pending.isEmpty: return (nil, .success(live))
                    case let settings? where try !update.requiresRestore(before: settings): return nil
                    default:
                        let restored = try device.restore(update)
                        let result = restored.failure.map(Result<Snapshot, TrackpadError>.failure) ?? restored.effective
                        return (restored.pending.isEmpty ? nil : restored, result)
                    }
                }, apply: { settings, live throws(TrackpadError) in try device.apply(settings, replacing: live) }, combine: { held, update throws(TrackpadError) in try held.coalescing(update) },
                confirm: { update, _ throws(TrackpadError) in
                    try update.failure?.raise()
                    return try update.effective.get()
                })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchDevice {
    @concurrent public func hold(
        _ settings: some AsyncSequence<TrackpadSettings, Never> & Sendable, onReading report: @Sendable (Result<HeldSettings<TrackpadSettings.Snapshot>, TrackpadError>) async -> Void
    ) async {
        var hold = TrackpadSettings.Hold(self)
        await settings.held(rechecking: TrackpadSettings.changes, releasing: .init(), applying: { settings in await report(Result { () throws(TrackpadError) in try hold.receive(settings) }) })
    }

    public func readSettings() throws(TrackpadError) -> TrackpadSettings.Snapshot { try TrackpadSettings.Attachment(self).read() }

    public func apply(_ change: TrackpadSettings, replacing snapshot: TrackpadSettings.Snapshot) throws(TrackpadError) -> TrackpadSettings.Update {
        try TrackpadError.checkCancellation()
        return try TrackpadSettings.Attachment(self).port.apply(change, replacing: snapshot)
    }

    public func restore(_ update: TrackpadSettings.Update) throws(TrackpadError) -> TrackpadSettings.Update { try TrackpadSettings.Attachment(self).port.restore(update) }
}

extension TrackpadSettings.Observation {
    fileprivate init(_ raw: Any?) { self = raw.map { value in decodedProperty(value, as: Bool.self).map(Self.boolean) ?? RegistryEntry.integer(value).map(Self.integer) ?? .malformed } ?? .absent }

    fileprivate var number: NSNumber? {
        switch self {
        case .boolean(let flag): NSNumber(value: flag)
        case .integer(let word): NSNumber(value: word)
        case .absent, .malformed, .unavailable: nil
        }
    }
}

extension TrackpadSettings {
    private static func push(_ parameters: CFDictionary, submit: (() -> Update.Attempt) -> Update.Attempt) -> Update.Attempt {
        let service = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        switch service {
        case IO_OBJECT_NULL: return .skipped(.unavailable)
        default:
            var connection = io_connect_t()
            let opened = unsafe IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection)
            let attempt =
                opened == KERN_SUCCESS
                ? submit {
                    let status = IOHIDSetCFTypeParameter(connection, kIOHIDParametersKey as CFString, parameters)
                    return status == KERN_SUCCESS ? .submitted(nil) : .failed(.hidSystemWriteFailed(status))
                } : .skipped(.hidSystemOpenFailed(opened))
            let closed = opened == KERN_SUCCESS ? IOServiceClose(connection) : nil
            let released = IOObjectRelease(service)
            let cleanup: [TrackpadError?] = [closed.flatMap { $0 == KERN_SUCCESS ? nil : .hidSystemCloseFailed($0) }, released == KERN_SUCCESS ? nil : .hidSystemReleaseFailed(released)]
            return switch attempt {
            case .skipped(let error): .skipped(error.adding(cleanup))
            case .failed(let error): .failed(error.adding(cleanup))
            case .unchanged, .interrupted, .submitted: .submitted(TrackpadError(cleanup))
            }
        }
    }

    private enum Notice {
        case kernelPreference
        case distributed(Notification.Name)

        var name: Notification.Name? {
            switch self {
            case .kernelPreference: nil
            case .distributed(let name): name
            }
        }

        func post(for domain: Domain) {
            switch self {
            case .kernelPreference: BSKernelPreferenceChanged(domain.rawValue as CFString)
            case .distributed(let name): DistributedNotificationCenter.default().postNotificationName(name, object: nil, deliverImmediately: true)
            }
        }
    }

    private static let notices: [(notice: Notice, concerns: @Sendable (Address) -> Bool)] = [
        (.kernelPreference, { address in address.store == .preferences }), (.distributed(.trackpadDomainDidChange), { address in address.store == .preferences }),
        (.distributed(.trackpadPropertyDidChange), { address in address.store == .sharedDriver }), (.distributed(.forceSuppressedDidChange), { address in address.key == .forceSuppressed }),
        (.distributed(.tapBehaviorDidChange), { address in [.clicking, .dragging, .dragLock, .tapBehavior].contains(address.key) }),
        (.distributed(.threeFingerDragDidChange), { address in [.threeFingerDrag, .threeFingerDragGesture].contains(address.key) })
    ]

    fileprivate static var changes: AsyncStream<Void> { DistributedNotificationCenter.notifications(named: Set(notices.compactMap(\.notice.name))) { _ in () } }

    private static func notify(_ domain: Domain, _ changes: Set<Address>) { notices.filter { _, concerns in changes.contains(where: concerns) }.forEach { notice, _ in notice.post(for: domain) } }
}
