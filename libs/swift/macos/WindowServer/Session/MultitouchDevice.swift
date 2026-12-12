public import Errors
internal import Foundation
internal import IOKit
internal import IOKit.hidsystem
internal import PrivateSPI
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct MultitouchContact: Equatable, Hashable, Sendable {
    public let pathID: Int32
    public let fingerID: Int32
    public let rawState: UInt32
    public let x: Double
    public let y: Double
    public let majorAxis: Double
    public let minorAxis: Double
    public let angle: Double
    public let pressure: Double

    public init(pathID: Int32, fingerID: Int32, rawState: UInt32, x: Double, y: Double, majorAxis: Double, minorAxis: Double, angle: Double, pressure: Double) {
        self.pathID = pathID
        self.fingerID = fingerID
        self.rawState = rawState
        self.x = x
        self.y = y
        self.majorAxis = majorAxis
        self.minorAxis = minorAxis
        self.angle = angle
        self.pressure = pressure
    }

    fileprivate init(_ touch: MTTouch) {
        self.init(
            pathID: touch.path_index, fingerID: touch.finger_id, rawState: UInt32(clamping: touch.state), x: Double(touch.normalized.position.x), y: Double(touch.normalized.position.y),
            majorAxis: Double(touch.major_axis), minorAxis: Double(touch.minor_axis), angle: Double(touch.angle), pressure: Double(touch.z_total))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum MultitouchDevice: Sendable {
    // --- [DEVICES]

    public static let isAvailable =
        if #_hasSymbol(MTDeviceCreateList), #_hasSymbol(MTDeviceCreateFromDeviceID), #_hasSymbol(unsafe MTDeviceGetDeviceID), #_hasSymbol(MTDeviceIsBuiltIn), #_hasSymbol(MTDeviceGetService),
            #_hasSymbol(MTDeviceStart), #_hasSymbol(MTDeviceStop), #_hasSymbol(unsafe MTRegisterContactFrameCallbackWithRefcon), #_hasSymbol(unsafe MTUnregisterContactFrameCallback)
        { true } else { false }

    public static func deviceIDs(builtInOnly: Bool = false) -> [UInt64] {
        ((isAvailable ? MTDeviceCreateList() : nil) as? [MTDevice] ?? []).filter { device in !builtInOnly || MTDeviceIsBuiltIn(device) }.compactMap { device in
            written(0) { id in unsafe MTDeviceGetDeviceID(device, &id) }
        }.filter { id in id != 0 }
    }

    public static func senderID(for deviceID: UInt64) -> UInt64? {
        let isEventService: (io_registry_entry_t) -> Bool = { entry in unsafe IOObjectConformsTo(entry, "IOHIDEventService") != 0 }
        return device(deviceID).flatMap { device in
            withExtendedLifetime(device) {
                let ancestry = Array(
                    sequence(first: MTDeviceGetService(device)) { entry in isEventService(entry) ? nil : written(0) { parent in unsafe IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) }
                    }.prefix(32))
                defer { ancestry.dropFirst().forEach { entry in IOObjectRelease(entry) } }
                return ancestry.last.flatMap { entry in isEventService(entry) ? written(0) { id in unsafe IORegistryEntryGetRegistryEntryID(entry, &id) } : nil }
            }
        }
    }

    private static func device(_ deviceID: UInt64) -> MTDevice? { isAvailable ? MTDeviceCreateFromDeviceID(deviceID) : nil }

    private static func written<Value>(_ initial: Value, by call: (inout Value) -> Int32) -> Value? {
        var value = initial
        return call(&value) == KERN_SUCCESS ? value : nil
    }

    // --- [STREAMS]

    private static let tokens = Atomic<UInt>(1)
    private static let streams = Mutex<[UInt: (deviceID: UInt64, device: MTDevice, handler: @Sendable (UInt64, [MultitouchContact], Double, Int32) -> Void)]>([:])
    private static let frameCallback: @Sendable @convention(c) (MTDevice, UnsafePointer<MTTouch>?, Int32, Double, Int32, UnsafeMutableRawPointer?) -> Void = {
        _, touches, count, timestamp, frame, refcon in
        _ = streams.withLock { streams in streams[UInt(bitPattern: refcon)] }.map { stream in
            unsafe stream.handler(stream.deviceID, touches.map { touches in unsafe UnsafeBufferPointer(start: touches, count: Int(max(count, 0))).map(MultitouchContact.init) } ?? [], timestamp, frame)
        }
    }

    public static func startStream(deviceID: UInt64, handler: @escaping @Sendable (UInt64, [MultitouchContact], Double, Int32) -> Void) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void
    {
        let token = tokens.add(1, ordering: .relaxed).oldValue
        let stop: @Sendable () -> Void = {
            _ = streams.withLock { streams in streams.removeValue(forKey: token) }.map { stream in
                _ = unsafe MTUnregisterContactFrameCallback(stream.device, frameCallback)
                _ = MTDeviceStop(stream.device)
            }
        }
        let started: Result<Void, DomainError<WindowServerReason>> =
            device(deviceID).map { device in
                streams.withLock { streams in streams[token] = (deviceID, device, handler) }
                return unsafe MTRegisterContactFrameCallbackWithRefcon(device, frameCallback, UnsafeMutableRawPointer(bitPattern: token)) && MTDeviceStart(device, 0) == 0
                    ? .success(()) : .failure(DomainError(subject: "MTDeviceStart(\(deviceID))", reason: .refused))
            } ?? .failure(DomainError(subject: "MTDeviceCreateFromDeviceID(\(deviceID))", reason: .absent))
        switch started {
        case .success: return stop
        case .failure(let refusal):
            stop()
            throw refusal
        }
    }

    // --- [ACTUATOR]

    private static let actuates = if #_hasSymbol(MTActuatorCreateFromDeviceID), #_hasSymbol(MTActuatorOpen), #_hasSymbol(MTActuatorActuate), #_hasSymbol(MTActuatorClose) { true } else { false }

    @discardableResult public static func actuateHaptic(deviceID: UInt64, actuationID: Int32, flags: UInt32, intensity: Float, duration: Float) -> Bool {
        (actuates ? MTActuatorCreateFromDeviceID(deviceID) : nil).map { actuator -> Bool in
            let statuses: [Int32] = MTActuatorOpen(actuator) == 0 ? [MTActuatorActuate(actuator, actuationID, flags, intensity, duration), MTActuatorClose(actuator)] : [1]
            return statuses.allSatisfy { status in status == 0 }
        } ?? false
    }

    // --- [KEY_MAPPING]

    @discardableResult public static func setUserKeyMapping(source: UInt64, destination: UInt64?) -> Bool {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let kept = (IOHIDEventSystemClientCopyProperty(client, kIOHIDUserKeyUsageMapKey as CFString) as? [Any] ?? []).filter { entry in
            ((entry as? [String: Any])?[kIOHIDKeyboardModifierMappingSrcKey] as? UInt64) != source
        }
        let added: [Any] = destination.map { destination in [[kIOHIDKeyboardModifierMappingSrcKey: source, kIOHIDKeyboardModifierMappingDstKey: destination]] } ?? []
        return IOHIDEventSystemClientSetProperty(client, kIOHIDUserKeyUsageMapKey as CFString, (kept + added) as CFArray)
    }
}
