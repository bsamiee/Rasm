internal import Concurrency
internal import Foundation
internal import IOKit
internal import IOKit.hidsystem
internal import MacOSSPI
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public enum MultitouchDevice {
    // --- [DEVICES]

    public struct Attachment: Hashable, Sendable {
        public let id: UInt64
        public let registryID: UInt64?
        public let senderID: UInt64?

        public init(id: UInt64, registryID: UInt64? = nil, senderID: UInt64? = nil) {
            (self.id, self.registryID, self.senderID) = (id, registryID, senderID)
        }
    }

    public static var supportsFrameStreaming: Bool {
        unsafe MTDeviceCreateList != nil
            && MTDeviceGetDeviceID != nil
            && MTDeviceCreateFromDeviceID != nil
            && MTRegisterContactFrameCallbackWithRefcon != nil
            && MTUnregisterContactFrameCallback != nil
            && MTDeviceStart != nil
            && MTDeviceStop != nil
            && MTDeviceIsRunning != nil
    }

    public static func attachedDevices(builtInOnly: Bool = false, maxAncestryDepth: Int = 32) -> [Attachment]? {
        let depth = max(1, maxAncestryDepth)
        return switch unsafe (supportsFrameStreaming, MTDeviceGetDeviceID, MTDeviceIsBuiltIn) {
        case (true, let read?, let builtIn) where !builtInOnly || builtIn != nil:
            (unsafe MTDeviceCreateList?()?.takeRetainedValue() as? [MTDevice]).flatMap { devices in
                let attachments = devices.lazy
                    .filter { device in !builtInOnly || builtIn?(device) == true }
                    .map { device in
                        written(0) { id in unsafe read(device, &id) }.map {
                            Attachment(
                                id: $0,
                                registryID: registryID(for: device),
                                senderID: senderID(for: device, maxAncestryDepth: depth)
                            )
                        }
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
            case let service? where service != IO_OBJECT_NULL:
                written(0) { id in unsafe IORegistryEntryGetRegistryEntryID(service, &id) }
            case .some, nil: nil
            }
        }
    }

    private static func senderID(for device: MTDevice, maxAncestryDepth: Int) -> UInt64? {
        let isEventService = { (entry: io_registry_entry_t) in unsafe IOObjectConformsTo(entry, "IOHIDEventService") != 0 }
        return withExtendedLifetime(device) {
            let ancestry = (MTDeviceGetService?(device))
                .flatMap { service in service == IO_OBJECT_NULL ? nil : service }
                .map { service in
                    Array(
                        sequence(first: service) { entry in
                            isEventService(entry)
                                ? nil
                                : written(0) { parent in unsafe IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) }
                        }.prefix(maxAncestryDepth)
                    )
                } ?? []
            defer { ancestry.dropFirst().forEach { entry in IOObjectRelease(entry) } }
            return ancestry.last.flatMap { entry in
                isEventService(entry) ? written(0) { id in unsafe IORegistryEntryGetRegistryEntryID(entry, &id) } : nil
            }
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

    /// Returns 0 for every frame so system gestures still observe the frames.
    private static let frameCallback: MTContactFrameCallback = { _, touches, count, timestamp, frame, refcon in
        let valid = count >= 0 && (0..<Double(Int64.max)).contains(timestamp) && unsafe (count == 0 || touches != nil)
        let deliver = valid ? unsafe frames[refcon] : nil
        switch deliver {
        case let deliver?:
            let buffer = unsafe UnsafeBufferPointer(start: touches, count: Int(count))
            deliver(unsafe buffer.map(MultitouchContact.init), .seconds(timestamp), frame)
        case nil: ()
        }
        return 0
    }

    /// Starts observing contact frames for a single attached trackpad device.
    /// Close stops delivery before modifying the native callback table, and a stopped device reporting `kIOReturnNotOpen` already lacks its callback.
    public static func startStream(
        for attachment: Attachment,
        handler: @escaping @Sendable (_ contacts: [MultitouchContact], _ timestamp: Duration, _ frame: UInt64) -> Void
    ) throws(TrackpadError) -> @Sendable () -> Void {
        let deviceID = attachment.id
        let previous = liveDevices.withLock { devices in devices.updateValue(.leased, forKey: deviceID) }
        switch previous {
        case .leased: throw TrackpadError(.alreadyStreaming)
        case .unresolved(let close) where !close():
            liveDevices.withLock { devices in devices[deviceID] = .unresolved(close) }
            throw TrackpadError(.closePending)
        case .unresolved, nil: ()
        }
        let reservation = Mutex<UInt64?>(deviceID)
        defer {
            switch reservation.withLock({ id in id.take() }) {
            case let id?: liveDevices.withLock { devices in _ = devices.removeValue(forKey: id) }
            case nil: ()
            }
        }
        let (device, register, unregister, start, stop, isRunning) =
            switch unsafe (
                MTDeviceCreateFromDeviceID?(deviceID)?.takeRetainedValue(),
                MTRegisterContactFrameCallbackWithRefcon,
                MTUnregisterContactFrameCallback,
                MTDeviceStart,
                MTDeviceStop,
                MTDeviceIsRunning
            ) {
            case (let device?, let register?, let unregister?, let start?, let stop?, let isRunning?):
                unsafe (device, register, unregister, start, stop, isRunning)
            case (nil, .some, .some, .some, .some, .some): throw TrackpadError(.deviceNotFound(deviceID))
            default: throw TrackpadError(.unavailable)
            }
        let verified: Result<Void, TrackpadError> =
            switch (attachment.registryID.map { expected in registryID(for: device) == expected } ?? true, isRunning(device)) {
            case (false, _): .failure(.init(.deviceNotFound(deviceID)))
            case (true, true): .failure(.init(.alreadyStreaming))
            case (true, false): .success(())
            }
        try verified.get()
        let registration = frames.register(handler)
        let registered: Result<Void, TrackpadError> =
            unsafe register(device, frameCallback, registration.context) ? .success(()) : .failure(.init(.registrationFailed))
        try registered.get()
        let close = { @Sendable in
            let status = stop(device)
            switch (status, isRunning(device)) {
            case (KERN_SUCCESS, _), (kIOReturnNotOpen, false):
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
        reservation.withLock { id in id = nil }
        switch start(device, 0) {
        case KERN_SUCCESS: return stream.close
        case let status:
            stream.close()
            throw TrackpadError(.startFailed(status))
        }
    }

    // --- [ACTUATOR]

    @discardableResult public static func actuateHaptic(deviceID: UInt64, actuationID: Int32, flags: UInt32, intensity: Float, duration: Float) -> Bool {
        switch (unsafe MTActuatorCreateFromDeviceID?(deviceID)?.takeRetainedValue(), MTActuatorOpen, MTActuatorActuate, MTActuatorClose) {
        case (let actuator?, let open?, let actuate?, let close?) where open(actuator) == KERN_SUCCESS:
            [actuate(actuator, actuationID, flags, intensity, duration), close(actuator)].allSatisfy { status in status == KERN_SUCCESS }
        case (_, _, _, _): false
        }
    }
}
