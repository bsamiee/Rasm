internal import Concurrency
public import Errors
internal import Foundation
internal import IOKit
internal import IOKit.hidsystem
internal import PrivateSPI

// --- [TYPES] ---------------------------------------------------------------------------

public enum TouchContactState: UInt32, Hashable, Codable, Sendable, CaseIterable {
    case notTracking
    case startInRange
    case hoverInRange
    case makeTouch
    case touching
    case breakTouch
    case lingerInRange
    case outOfRange

    public var isTouching: Bool {
        switch self {
        case .makeTouch, .touching: true
        case .notTracking, .startInRange, .hoverInRange, .breakTouch, .lingerInRange, .outOfRange: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MultitouchContact: Hashable, Sendable {
    public let pathID: Int32
    public let fingerID: Int32
    public let state: TouchContactState
    public let x: Double
    public let y: Double
    public internal(set) var majorAxis = 0.0
    public internal(set) var minorAxis = 0.0
    public internal(set) var angle = 0.0
    public internal(set) var pressure = 1.0
}

extension MultitouchContact {
    fileprivate init(_ touch: MTTouch) {
        self.init(
            pathID: touch.path_index, fingerID: touch.finger_id, state: TouchContactState(rawValue: UInt32(clamping: touch.state)) ?? .notTracking, x: Double(touch.normalized.position.x),
            y: Double(touch.normalized.position.y), majorAxis: Double(touch.major_axis), minorAxis: Double(touch.minor_axis), angle: Double(touch.angle), pressure: Double(touch.z_total))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum MultitouchDevice {
    // --- [DEVICES]

    public static func deviceIDs(builtInOnly: Bool = false) -> [UInt64]? {
        (unsafe MTDeviceCreateList?()?.takeRetainedValue() as? [MTDevice]).map { devices in
            devices.filter { device in !builtInOnly || MTDeviceIsBuiltIn?(device) == true }.compactMap { device in written(0) { id in unsafe MTDeviceGetDeviceID?(device, &id) } }.filter { id in
                id != 0
            }
        }
    }

    public static func senderID(for deviceID: UInt64) -> UInt64? {
        let isEventService = { (entry: io_registry_entry_t) in unsafe IOObjectConformsTo(entry, "IOHIDEventService") != 0 }
        return unsafe (MTDeviceCreateFromDeviceID?(deviceID)?.takeRetainedValue()).flatMap { device in
            let ancestry = Array(
                sequence(first: MTDeviceGetService?(device) ?? IO_OBJECT_NULL) { entry in
                    isEventService(entry) ? nil : written(0) { parent in unsafe IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) }
                }.prefix(32))
            let sender = ancestry.last.flatMap { entry in isEventService(entry) ? written(0) { id in unsafe IORegistryEntryGetRegistryEntryID(entry, &id) } : nil }
            ancestry.dropFirst().forEach { entry in IOObjectRelease(entry) }
            return sender
        }
    }

    private static func written<Value>(_ initial: Value, by call: (inout Value) -> Int32?) -> Value? {
        var value = initial
        return call(&value) == KERN_SUCCESS ? value : nil
    }

    // --- [STREAMS]

    private static let frames = CallbackRegistry<@Sendable (_ contacts: [MultitouchContact], _ timestamp: Duration, _ frame: Int32) -> Void>()

    private static let frameCallback: MTContactFrameCallback = { _, touches, count, timestamp, frame, refcon in
        _ = unsafe (timestamp.isFinite ? frames[refcon] : nil).map { deliver in
            unsafe deliver(touches.map { touches in unsafe UnsafeBufferPointer(start: touches, count: Int(max(count, 0))).map(MultitouchContact.init) } ?? [], .seconds(timestamp), frame)
        }
    }

    public static func startStream(
        deviceID: UInt64, handler: @escaping @Sendable (_ contacts: [MultitouchContact], _ timestamp: Duration, _ frame: Int32) -> Void
    ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let device: MTDevice =
            switch unsafe MTDeviceCreateFromDeviceID?(deviceID)?.takeRetainedValue() {
            case let device?: device
            case nil: throw DomainError<WindowServerReason>(subject: "MTDeviceCreateFromDeviceID(\(deviceID))", reason: .absent)
            }
        let registration = frames.register(handler) { _ in
            _ = unsafe MTUnregisterContactFrameCallback?(device, frameCallback)
            _ = MTDeviceStop?(device)
        }
        let started = unsafe MTRegisterContactFrameCallbackWithRefcon?(device, frameCallback, registration.context) == true && MTDeviceStart?(device, 0) == 0
        return try
            (started ? .success(registration.cancel) : Result<@Sendable () -> Void, DomainError<WindowServerReason>>.failure(DomainError(subject: "MTDeviceStart(\(deviceID))", reason: .refused)))
            .get()
    }

    // --- [ACTUATOR]

    @discardableResult public static func actuateHaptic(deviceID: UInt64, actuationID: Int32, flags: UInt32, intensity: Float, duration: Float) -> Bool {
        unsafe (MTActuatorCreateFromDeviceID?(deviceID)?.takeRetainedValue()).map { (actuator: MTActuator) -> Bool in
            MTActuatorOpen?(actuator) == 0 && [MTActuatorActuate?(actuator, actuationID, flags, intensity, duration), MTActuatorClose?(actuator)].allSatisfy { (status: Int32?) in status == 0 }
        } ?? false
    }

    // --- [KEY_MAPPING]

    @discardableResult public static func setUserKeyMapping(source: UInt64, destination: UInt64?) -> Bool {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let mappings =
            (IOHIDEventSystemClientCopyProperty(client, kIOHIDUserKeyUsageMapKey as CFString) as? [[String: UInt64]] ?? []).filter { mapping in mapping[kIOHIDKeyboardModifierMappingSrcKey] != source }
            + (destination.map { destination in [[kIOHIDKeyboardModifierMappingSrcKey: source, kIOHIDKeyboardModifierMappingDstKey: destination]] } ?? [])
        return IOHIDEventSystemClientSetProperty(client, kIOHIDUserKeyUsageMapKey as CFString, mappings as CFArray)
    }
}
