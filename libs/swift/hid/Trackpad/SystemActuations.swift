internal import Concurrency
internal import CoreFoundation
internal import Encoding
internal import IOKit
internal import IOKit.hidsystem
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

actor SystemActuations {
    struct Attachment: Sendable {
        let device: MTDevice
        let actuator: MTActuator
        let id: UInt64

        init(_ target: MultitouchDevice) throws(TrackpadError) {
            let attachment = try target.openedActuator()
            id = try TrackpadError.require(attachment.handle.registryID, or: .deviceNotFound(target.id))
            (device, actuator) = (attachment.handle.device, attachment.actuator)
        }

        func read() throws(TrackpadError) -> Bool {
            let client = IOHIDEventSystemClient(allocator: kCFAllocatorDefault, type: .passive, attributes: nil)
            defer { extendLifetime(client) }
            let service = client?.copyService(registryID: id)
            let enabled = service.flatMap { IOHIDServiceClientCopyProperty($0, kMTDeviceSystemActuationsKey as CFString) }.flatMap { decodedProperty($0, as: Bool.self) }
            return try TrackpadError.require(enabled, or: .systemActuationsUnreadable(id))
        }

        func set(_ enabled: Bool) -> (observed: Bool?, failure: TrackpadError?) {
            defer { extendLifetime(device) }
            let status = actuator.setSystemActuationsEnabled(enabled)
            let readback = Result(catching: read)
            let write: TrackpadError? = status == KERN_SUCCESS ? nil : .systemActuationsWriteFailed(enabled: enabled, status: status)
            let mismatch: TrackpadError? = readback.success == !enabled ? .systemActuationsUnconfirmed(enabled: enabled) : nil
            return (readback.success, TrackpadError([write, readback.failure, mismatch]))
        }
    }

    static let shared = SystemActuations()
    private var claims: [UInt64: (originallyEnabled: Bool, count: Int)] = [:]

    func suppress(_ target: MultitouchDevice) throws(TrackpadError) -> (attachment: Attachment, originallyEnabled: Bool) {
        try TrackpadError.checkCancellation()
        let attachment = try Attachment(target)
        let enabled = try attachment.read()
        let claim = claims[attachment.id] ?? (originallyEnabled: enabled, count: 0)
        try TrackpadError.require(claim.count == 0 || !enabled, .systemActuationsUnconfirmed(enabled: false))
        try TrackpadError.checkCancellation()
        let attempt = enabled ? attachment.set(false) : nil
        try attempt?.failure?.adding([restore(attachment, observed: attempt?.observed)]).raise()
        claims[attachment.id] = (claim.originallyEnabled, claim.count + 1)
        return (attachment, claim.originallyEnabled)
    }

    func release(_ attachment: Attachment, after finished: Deferred<Void, Never>) async -> TrackpadError? {
        _ = await finished.outcome()
        claims[attachment.id]?.count -= 1
        let released = claims[attachment.id]?.count == 0 ? claims.removeValue(forKey: attachment.id) : nil
        return released?.originallyEnabled == true ? restore(attachment) : nil
    }

    func retry(_ target: MultitouchDevice) throws(TrackpadError) {
        let isOwed = target.registryID.map { id in claims[id]?.count == 0 } ?? claims.values.contains { claim in claim.count == 0 }
        let attachment = try isOwed ? Attachment(target) : nil
        let owed = attachment.flatMap { attachment in claims[attachment.id]?.count == 0 ? attachment : nil }
        try owed.flatMap { attachment throws(TrackpadError) in try restore(attachment, observed: attachment.read()) }?.raise()
    }

    private func restore(_ attachment: Attachment, observed: Bool? = nil) -> TrackpadError? {
        let attempt = observed == true ? nil : withTaskCancellationShield { attachment.set(true) }
        claims[attachment.id] = (attempt?.observed ?? observed) == true ? nil : (true, 0)
        return attempt?.failure
    }
}
