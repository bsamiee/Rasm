private import Algorithms
private import Concurrency
private import CoreFoundation
private import Darwin
private import Encoding
private import Foundation
private import HIDDevices
private import IOKit
private import IOKit.hid
private import IOKit.hidsystem
private import MacOSSPI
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
            try TrackpadError.require(MTDevice.canReadIdentity() && MTDevice.canReadService(), .unavailable)
            let live = try MultitouchDevice.Handle(opening: target)
            handle = live.device
            entry = try TrackpadError.require(live.entry, or: .deviceNotFound(target.id))
            device = try TrackpadError.require(live.descriptor(), or: .deviceNotFound(target.id))
            try TrackpadError.require(device.id == target.id && device.registryID != nil, .deviceNotFound(target.id))
            domain = try TrackpadError.require(device.preferenceDomain, or: .missingPreferenceDomain)
        }

        var port: Port { Port(read: read, write: write, notify: TrackpadSettings.notify) }

        private var attached: Bool { unsafe IORegistryEntryInPlane(entry.object, kIOServicePlane) != 0 }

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
            case nil: entry.property("MultitouchPreferences") as? [String: Any]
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
                device: device, domain: domain, supportsInertia: Observation(entry.property(Key.momentumScroll.rawValue)).flag,
                supportsThreeFingerDrag: Observation(entry.property(Key.threeFingerDrag.rawValue)).flag, canDisable: Observation(entry.property(kIOHIDPrimaryTrackpadCanBeDisabledKey)).flag,
                forced: Set(Store.preferences.keys.filter(forced)), observations: Dictionary(uniqueKeysWithValues: readings))
            try TrackpadError.require(attached, .deviceNotFound(device.id))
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
                    let unavailable: TrackpadError? = !attached ? .deviceNotFound(device.id) : Task.isCancelled ? .cancelled : nil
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchDevice {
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
        default: nil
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
            default: .submitted(TrackpadError(cleanup))
            }
        }
    }

    private static func notify(_ domain: Domain, _ changes: Set<Address>) {
        let preferences = changes.contains { $0.store == .preferences }
        (preferences ? BSKernelPreferenceChanged : nil)?(domain.rawValue as CFString)
        let keys = Set(changes.map(\.key))
        let notifications: [String?] = [
            preferences ? "com.apple.AppleMultitouchTrackpadDomainDidChangeNotification" : nil,
            changes.contains { $0.store == .sharedDriver } ? "com.apple.IOTrackpadPropertyDidChangeNotification" : nil,
            keys.contains(.forceSuppressed) ? "com.apple.ForceSuppressedDidChangeNotification" : nil,
            keys.isDisjoint(with: [.clicking, .dragging, .dragLock, .tapBehavior]) ? nil : "TapBehaviorDidChangeNotification",
            keys.isDisjoint(with: [.threeFingerDrag, .threeFingerDragGesture]) ? nil : "3FDragDidChangeNotification"
        ]
        let center = DistributedNotificationCenter.default()
        notifications.compacted().forEach { center.postNotificationName(.init($0), object: nil, deliverImmediately: true) }
    }
}
