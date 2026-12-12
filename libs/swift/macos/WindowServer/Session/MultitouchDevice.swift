internal import Concurrency
package import Encoding
internal import Foundation
internal import IOKit
internal import IOKit.hidsystem
internal import PrivateSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package struct TouchContactState: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
    package let rawValue: UInt32

    package init(rawValue: UInt32) { self.rawValue = rawValue }

    package static let notTracking = Self(rawValue: 0)
    package static let startInRange = Self(rawValue: 1)
    package static let hoverInRange = Self(rawValue: 2)
    package static let makeTouch = Self(rawValue: 3)
    package static let touching = Self(rawValue: 4)
    package static let breakTouch = Self(rawValue: 5)
    package static let lingerInRange = Self(rawValue: 6)
    package static let outOfRange = Self(rawValue: 7)

    package static let allCases: [Self] = [.notTracking, .startInRange, .hoverInRange, .makeTouch, .touching, .breakTouch, .lingerInRange, .outOfRange]

    package var isTouching: Bool { self == .makeTouch || self == .touching }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct MultitouchContact: Hashable, Sendable {
    package let pathID: Int32
    package let fingerID: Int32
    package let state: TouchContactState
    package let x: Double
    package let y: Double
    package internal(set) var majorAxis = 0.0
    package internal(set) var minorAxis = 0.0
    package internal(set) var angle = 0.0
    package internal(set) var pressure = 1.0
}

extension MultitouchContact {
    fileprivate init(_ touch: MTTouch) {
        self.init(
            pathID: touch.path_index, fingerID: touch.finger_id, state: TouchContactState(rawValue: UInt32(bitPattern: touch.state)), x: Double(touch.normalized.position.x),
            y: Double(touch.normalized.position.y), majorAxis: Double(touch.major_axis), minorAxis: Double(touch.minor_axis), angle: Double(touch.angle), pressure: Double(touch.z_total))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package enum MultitouchDevice {
    // --- [DEVICES]

    package struct Attachment: Hashable, Sendable {
        package let id: UInt64
        package let registryID: UInt64?
        package let senderID: UInt64?

        package init(id: UInt64, registryID: UInt64? = nil, senderID: UInt64? = nil) { (self.id, self.registryID, self.senderID) = (id, registryID, senderID) }
    }

    package static var supportsFrameStreaming: Bool {
        unsafe MTDeviceCreateList != nil && MTDeviceGetDeviceID != nil && MTDeviceCreateFromDeviceID != nil && MTRegisterContactFrameCallbackWithRefcon != nil
            && MTUnregisterContactFrameCallback != nil && MTDeviceStart != nil && MTDeviceStop != nil && MTDeviceIsRunning != nil
    }

    package static func attachedDevices(builtInOnly: Bool = false) -> [Attachment]? {
        switch unsafe (supportsFrameStreaming, MTDeviceGetDeviceID, MTDeviceIsBuiltIn) {
        case (true, let read?, let builtIn) where !builtInOnly || builtIn != nil:
            (unsafe MTDeviceCreateList?()?.takeRetainedValue() as? [MTDevice]).flatMap { devices in
                let attachments = devices.lazy.filter { device in !builtInOnly || builtIn?(device) == true }.map { device in
                    written(0) { id in unsafe read(device, &id) }.map { Attachment(id: $0, registryID: registryID(for: device), senderID: senderID(for: device)) }
                }
                let identified = Array(attachments)
                return identified.contains(nil) ? nil : identified.compactMap(\.self).filter { $0.id != 0 }
            }
        default: nil
        }
    }

    private static func registryID(for device: MTDevice) -> UInt64? {
        withExtendedLifetime(device) {
            switch MTDeviceGetService?(device) {
            case let service? where service != IO_OBJECT_NULL: written(0) { id in unsafe IORegistryEntryGetRegistryEntryID(service, &id) }
            case .some, nil: nil
            }
        }
    }

    private static func senderID(for device: MTDevice) -> UInt64? {
        let isEventService = { (entry: io_registry_entry_t) in unsafe IOObjectConformsTo(entry, "IOHIDEventService") != 0 }
        return withExtendedLifetime(device) {
            let ancestry =
                (MTDeviceGetService?(device)).flatMap { service in service == IO_OBJECT_NULL ? nil : service }.map { service in
                    Array(sequence(first: service) { entry in isEventService(entry) ? nil : written(0) { parent in unsafe IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) } }.prefix(32))
                } ?? []
            defer { ancestry.dropFirst().forEach { entry in IOObjectRelease(entry) } }
            return ancestry.last.flatMap { entry in isEventService(entry) ? written(0) { id in unsafe IORegistryEntryGetRegistryEntryID(entry, &id) } : nil }
        }
    }

    private static func written<Value>(_ initial: Value, by call: (inout Value) -> Int32?) -> Value? {
        var value = initial
        return call(&value) == KERN_SUCCESS ? value : nil
    }

    // --- [STREAMS]

    private enum LeaseState: Sendable {
        case leased
        case unresolved(@Sendable () -> Bool)
    }

    private static let frames = CallbackRegistry<@Sendable (_ contacts: [MultitouchContact], _ timestamp: Duration, _ frame: UInt64) -> Void>()
    private static let liveDevices = Mutex<[UInt64: LeaseState]>([:])

    private final class StreamLease: Sendable {
        private let cleanup: Mutex<(@Sendable () -> Void)?>

        init(_ cleanup: @escaping @Sendable () -> Void) { self.cleanup = Mutex(cleanup) }

        deinit { close() }

        func close() { cleanup.withLock { current in current.take() }?() }
    }

    private static let frameCallback: MTContactFrameCallback = { _, touches, count, timestamp, frame, refcon in
        switch (count, timestamp) {
        case (0..., 0..<Double(Int64.max)) where unsafe (count == 0 || touches != nil):
            _ = unsafe frames[refcon].map { deliver in
                let buffer = unsafe UnsafeBufferPointer(start: touches, count: Int(count))
                deliver(unsafe buffer.map(MultitouchContact.init), .seconds(timestamp), frame)
            }
        default: break
        }
        // Observe frames without consuming system gestures.
        return 0
    }

    /// A handler that has acquired its callback can finish during close.
    package static func startStream(
        for attachment: Attachment, handler: @escaping @Sendable (_ contacts: [MultitouchContact], _ timestamp: Duration, _ frame: UInt64) -> Void
    ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let deviceID = attachment.id
        let subject = "MultitouchSupport device \(deviceID)"
        let previous = liveDevices.withLock { devices in devices.updateValue(.leased, forKey: deviceID) }
        switch previous {
        case .leased: throw .init(.invalidOperation, subject: subject)
        case .unresolved(let close) where !close():
            liveDevices.withLock { devices in devices[deviceID] = .unresolved(close) }
            throw .init(subject: subject, reason: .unansweredMayHaveRun)
        case .unresolved, nil: break
        }
        var ownsReservation = true
        defer {
            switch ownsReservation {
            case true: _ = liveDevices.withLock { devices in devices.removeValue(forKey: deviceID) }
            case false: break
            }
        }
        let (device, register, unregister, start, stop, isRunning) =
            switch unsafe (
                MTDeviceCreateFromDeviceID?(deviceID)?.takeRetainedValue(), MTRegisterContactFrameCallbackWithRefcon, MTUnregisterContactFrameCallback, MTDeviceStart, MTDeviceStop, MTDeviceIsRunning
            ) {
            case let (device?, register?, unregister?, start?, stop?, isRunning?): unsafe (device, register, unregister, start, stop, isRunning)
            default: throw DomainError<WindowServerReason>(subject: subject, reason: .absent)
            }
        switch attachment.registryID {
        case let expected? where registryID(for: device) != expected: throw .init(subject: subject, reason: .absent)
        case .some, nil: break
        }
        try DomainError<WindowServerReason>.check(isRunning(device) ? .invalidOperation : .success, subject: subject)
        let registration = frames.register(handler)
        switch unsafe register(device, frameCallback, registration.context) {
        case false: throw .init(subject: subject, reason: .refused)
        case true: break
        }
        let close = { @Sendable in
            // Stop delivery before mutating the native callback table.
            let status = stop(device)
            switch (status, isRunning(device)) {
            case (KERN_SUCCESS, _), (kIOReturnNotOpen, false):
                // False means the callback is already absent for this nonnull device.
                _ = unsafe unregister(device, frameCallback)
                return true
            default: return false
            }
        }
        let stream = StreamLease {
            registration.cancel()
            let resolved = close()
            liveDevices.withLock { devices in devices[deviceID] = resolved ? nil : .unresolved(close) }
        }
        ownsReservation = false
        switch start(device, 0) {
        case KERN_SUCCESS: return stream.close
        default:
            stream.close()
            throw .init(subject: subject, reason: .refused)
        }
    }

    // --- [ACTUATOR]

    @discardableResult package static func actuateHaptic(deviceID: UInt64, actuationID: Int32, flags: UInt32, intensity: Float, duration: Float) -> Bool {
        switch (unsafe MTActuatorCreateFromDeviceID?(deviceID)?.takeRetainedValue(), MTActuatorOpen, MTActuatorActuate, MTActuatorClose) {
        case let (actuator?, open?, actuate?, close?) where open(actuator) == KERN_SUCCESS:
            [actuate(actuator, actuationID, flags, intensity, duration), close(actuator)].allSatisfy { status in status == KERN_SUCCESS }
        case (_, _, _, _): false
        }
    }

    // --- [KEY_MAPPING]

    private static let keyMapping = Mutex(())

    @discardableResult package static func setUserKeyMapping(source: UInt64, destination: UInt64?) -> Bool {
        keyMapping.withLock { _ in
            let client: IOHIDEventSystemClient? = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
            let property = kIOHIDUserKeyUsageMapKey as CFString
            return client.map { client in
                let current: [Any]? =
                    switch IOHIDEventSystemClientCopyProperty(client, property) {
                    case let entries as [Any]: entries
                    case nil: []
                    case .some: nil
                    }
                return current.map { entries in
                    let mappings = entries.filter { entry in (entry as? [String: Any])?[kIOHIDKeyboardModifierMappingSrcKey] as? UInt64 != source }
                    let replacement = destination.map { destination in [[kIOHIDKeyboardModifierMappingSrcKey: source, kIOHIDKeyboardModifierMappingDstKey: destination]] } ?? []
                    return IOHIDEventSystemClientSetProperty(client, property, (mappings + replacement) as CFArray)
                } ?? false
            } ?? false
        }
    }
}
