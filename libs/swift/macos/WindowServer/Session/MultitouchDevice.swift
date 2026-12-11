public import Errors
internal import Foundation
internal import PrivateSPI.Multitouch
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

    public init(
        pathID: Int32,
        fingerID: Int32,
        rawState: UInt32,
        x: Double,
        y: Double,
        majorAxis: Double,
        minorAxis: Double,
        angle: Double,
        pressure: Double,
    ) {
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

    fileprivate init(_ contact: MTContact) {
        pathID = contact.path_id
        fingerID = contact.finger_id
        rawState = contact.state
        x = Double(contact.x)
        y = Double(contact.y)
        majorAxis = Double(contact.major_axis)
        minorAxis = Double(contact.minor_axis)
        angle = Double(contact.angle)
        pressure = Double(contact.pressure)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private enum MultitouchStreamRegistry {
    struct Registration: Sendable {
        let handler: @Sendable (UInt64, [MultitouchContact], Double, Int32) -> Void
    }

    struct State: Sendable {
        var nextToken: UInt = 1
        var registrations: [UInt: Registration] = [:]
    }

    final class StreamBox: Sendable {
        private let slot: Mutex<MTStream?>

        init(_ stream: consuming MTStream) {
            slot = Mutex(stream)
        }

        func stop() {
            slot.withLock { current in current = nil }
        }
    }

    static let state = Mutex(State())

    static func start(
        deviceID: UInt64,
        handler: @escaping @Sendable (UInt64, [MultitouchContact], Double, Int32) -> Void,
    ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let token = state.withLock { current in
            let assigned = current.nextToken
            current.nextToken &+= 1
            current.registrations[assigned] = Registration(handler: handler)
            return assigned
        }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        var stream = MTStream(handle: 0)
        guard unsafe rasm_mt_stream_create(deviceID, multitouchDeviceTrampoline, context, &stream) else {
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
            throw DomainError<WindowServerReason>(subject: "MTDeviceStart(\(deviceID))", reason: .refused)
        }
        let box = StreamBox(consume stream)
        return { @Sendable in
            box.stop()
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
        }
    }

    @unsafe
    static func dispatch(
        deviceID: UInt64,
        contacts: UnsafePointer<MTContact>?,
        count: Int,
        timestamp: Double,
        frameNumber: Int32,
        context: UnsafeMutableRawPointer?,
    ) {
        guard let context = unsafe context else { return }
        let token = UInt(bitPattern: context)
        guard let registration = state.withLock({ current in current.registrations[token] }) else { return }
        let decoded: [MultitouchContact] =
            if let contacts = unsafe contacts, count > 0 {
                unsafe UnsafeBufferPointer(start: contacts, count: count).map(MultitouchContact.init)
            } else {
                []
            }
        registration.handler(deviceID, decoded, timestamp, frameNumber)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum MultitouchDevice: Sendable {
    public static var isAvailable: Bool {
        rasm_mt_available_check()
    }

    public static func deviceIDs(builtInOnly: Bool = false) -> [UInt64] {
        guard isAvailable else { return [] }
        var storage = [UInt64](repeating: 0, count: 16)
        var span: MutableSpan<UInt64>? = storage.mutableSpan
        var total = rasm_mt_device_ids_read(&span)
        _ = consume span
        if total > storage.count {
            storage = [UInt64](repeating: 0, count: total)
            var resized: MutableSpan<UInt64>? = storage.mutableSpan
            total = rasm_mt_device_ids_read(&resized)
            _ = consume resized
        }
        let discovered = storage.prefix(min(total, storage.count)).filter { id in id != 0 }
        return builtInOnly ? discovered.filter(rasm_mt_device_is_built_in_check) : discovered
    }

    public static func senderID(for deviceID: UInt64) -> UInt64? {
        var senderID: UInt64 = 0
        return unsafe rasm_mt_device_sender_id_get(deviceID, &senderID) ? senderID : nil
    }

    public static func startStream(
        deviceID: UInt64,
        handler: @escaping @Sendable (UInt64, [MultitouchContact], Double, Int32) -> Void,
    ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        try MultitouchStreamRegistry.start(deviceID: deviceID, handler: handler)
    }

    @discardableResult
    public static func actuateHaptic(
        deviceID: UInt64,
        actuationID: Int32,
        flags: UInt32,
        intensity: Float,
        duration: Float,
    ) -> Bool {
        rasm_mt_actuator_actuate(deviceID, actuationID, flags, intensity, duration)
    }

    @discardableResult
    public static func setUserKeyMapping(source: UInt64, destination: UInt64) -> Bool {
        rasm_mt_user_key_mapping_set(source, destination)
    }

    @discardableResult
    public static func removeUserKeyMapping(source: UInt64) -> Bool {
        rasm_mt_user_key_mapping_remove(source)
    }
}

private let multitouchDeviceTrampoline: @Sendable @convention(c) (UInt64, UnsafePointer<MTContact>?, Int, Double, Int32, UnsafeMutableRawPointer?) -> Void = {
    deviceID,
    contacts,
    count,
    timestamp,
    frameNumber,
    context in
    unsafe MultitouchStreamRegistry.dispatch(
        deviceID: deviceID,
        contacts: contacts,
        count: count,
        timestamp: timestamp,
        frameNumber: frameNumber,
        context: context,
    )
}
