internal import Carbon.OpenScripting
internal import Concurrency
public import CoreServices.AE
internal import Encoding
package import Foundation
public import Privacy
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private enum EventDispatch: Sendable {
    case queued
    case admitted
    case abandoned
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger where Self: UnsignedInteger & ConvertibleFromBytes {
    init?(codeString text: String) {
        let width = MemoryLayout<Self>.size
        switch text.unicodeScalars.count {
        case width:
            switch text.data(using: .macOSRoman) {
            case let data? where data.count == width: self = data.bytes.load(fromByteOffset: 0, as: Self.self, .bigEndian)
            default: return nil
            }
        case 2 + 2 * width where text.hasPrefix("0x") && text.dropFirst(2).allSatisfy(\.isHexDigit): self.init(text.dropFirst(2), radix: 16)
        default: return nil
        }
    }

    var codeString: String {
        withUnsafeBytes(of: bigEndian) { bytes in
            unsafe (bytes.contains { byte in byte < 0x20 || byte == 0x7F } ? nil : String(bytes: bytes, encoding: .macOSRoman)) ?? "0x" + bytes.hexEncodedString(uppercase: true)
        }
    }
}

extension UInt64 {
    init(eventClass: AEEventClass, eventID: AEEventID) { self = UInt64(eventClass) << AEEventID.bitWidth | UInt64(eventID) }

    var eventClass: AEEventClass { AEEventClass(truncatingIfNeeded: self >> AEEventID.bitWidth) }
    var eventID: AEEventID { AEEventID(truncatingIfNeeded: self) }
}

extension Array where Element == (AEKeyword, NSAppleEventDescriptor) {
    func requiringUniqueKeywords() throws(ApplicationError) -> Self {
        switch Set(lazy.map(\.0)).count {
        case count: self
        default: throw .encodingFailed
        }
    }
}

extension NSAppleEventDescriptor {
    package static func event(
        class eventClass: AEEventClass, id eventID: AEEventID, target: NSAppleEventDescriptor?, parameters: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = [],
        attributes: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = []
    ) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID, targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            .keyed(parameters, attributes: attributes)
    }

    static func list(_ items: some Sequence<NSAppleEventDescriptor>) -> NSAppleEventDescriptor { items.reduce(into: Self.list()) { list, item in list.insert(item, at: 0) } }

    static func record(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, as type: DescType) -> NSAppleEventDescriptor? { Self.record().keyed(fields).coerce(toDescriptorType: type) }

    private func keyed(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, attributes: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = []) -> Self {
        fields.forEach { keyword, descriptor in setDescriptor(descriptor, forKeyword: keyword) }
        attributes.forEach { keyword, descriptor in setAttribute(descriptor, forKeyword: keyword) }
        return self
    }

    static func specifier(_ desired: DescType, form: AppleEventValue.KeyForm, key: NSAppleEventDescriptor, in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        withExtendedLifetime((container, key)) { () -> NSAppleEventDescriptor? in
            switch unsafe (container.aeDesc?.pointee, key.aeDesc?.pointee) {
            case (var container?, var key?):
                var specifier = unsafe AEDesc()
                return switch unsafe CreateObjSpecifier(desired, &container, form.code, &key, false, &specifier) {
                case OSErr(noErr): unsafe NSAppleEventDescriptor(aeDescNoCopy: &specifier)
                default: nil
                }
            case (nil, _), (_, nil): return nil
            }
        }
    }

    static func withDeadline<Value: Sendable>(
        _ deadline: ContinuousClock.Instant?, expiring: () -> ApplicationError = { .deadlineExpired }, _ operation: @escaping @Sendable () async throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        switch deadline {
        case nil: try await operation()
        case let deadline?:
            switch try await Task.withDeadline(in: ContinuousClock.now.duration(to: deadline), clock: ContinuousClock(), operation) {
            case let value? where ContinuousClock.now < deadline: value
            case .some, nil: throw expiring()
            }
        }
    }

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor, to application: RunningApplication, by deadline: ContinuousClock.Instant?,
        options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))], formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        try ApplicationError.checkCancellation()
        let outcome = Deferred<Value, ApplicationError>()
        let dispatch = Mutex(EventDispatch.queued)
        let worker = Task(executorPreference: blockingCalls) {
            outcome.resolve(
                with: Result { () throws(ApplicationError) -> Value in
                    try ApplicationError.checkCancellation()
                    try application.requireLive()
                    let timeout = try dispatch.withLock { state throws(ApplicationError) -> TimeInterval in
                        try ApplicationError.checkCancellation()
                        let timeout: TimeInterval =
                            switch (state, deadline.map { ContinuousClock.now.duration(to: $0) }) {
                            case (.admitted, _), (.abandoned, _): throw .cancelled
                            case (.queued, nil): NSAppleEventTimeOutDefault
                            case (.queued, let remaining?) where remaining > .zero: remaining / .seconds(1)
                            case (.queued, .some): throw .deadlineExpired
                            }
                        state = .admitted
                        return timeout
                    }
                    try ApplicationError.checkCancellation()
                    let reply = try ApplicationError.catching { try event.sendEvent(options: options, timeout: timeout) }
                    let reported = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))
                    let status: OSStatus? = reported?.coerce(toDescriptorType: DescType(typeSInt32)).flatMap { code in code.data.count == MemoryLayout<OSStatus>.size ? code.int32Value : nil }
                    return switch (reported, status) {
                    case (nil, _), (_, noErr?): try reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
                    case (_?, nil): throw .invalidReply
                    case (_, let status?):
                        throw .replied(
                            AppleEventStatus(status),
                            message: (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                            offending: formatOffending.flatMap { format in reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) })
                    }
                })
        }
        defer { worker.cancel() }
        return try await withTaskCancellationHandler { () async throws(ApplicationError) -> Value in
            do throws(ApplicationError) {
                return try await withDeadline(
                    deadline,
                    expiring: {
                        dispatch.withLock { state in
                            switch state {
                            case .admitted: return .unanswered(AppleEventStatus(OSStatus(Task.isCancelled ? errAEWaitCanceled : errAETimeout)))
                            case .queued, .abandoned:
                                state = .abandoned
                                return Task.isCancelled ? .cancelled : .deadlineExpired
                            }
                        }
                    }, outcome.value)
            } catch .cancelled where dispatch.withLock({ $0 == .admitted }) { throw .unanswered(AppleEventStatus(OSStatus(errAEWaitCanceled))) }
        } onCancel: {
            dispatch.withLock { state in state = state == .queued ? .abandoned : state }
            worker.cancel()
        }
    }
}

extension Permission.Status {
    package func requireAutomation() throws(ApplicationError) {
        switch self {
        case .granted: ()
        case .denied, .restricted: throw .notPermitted(AppleEventStatus(OSStatus(errAEEventNotPermitted)))
        case .notDetermined: throw .notPermitted(AppleEventStatus(OSStatus(errAEEventWouldRequireUserConsent)))
        }
    }
}

extension RunningApplication {
    public func automationStatus(
        eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> Permission.Status {
        try ApplicationError.checkCancellation()
        let outcome = Deferred<Permission.Status, ApplicationError>()
        let worker = Task(executorPreference: blockingCalls) {
            outcome.resolve(
                with: Result { () throws(ApplicationError) in
                    try ApplicationError.checkCancellation()
                    try requireLive()
                    let target = NSAppleEventDescriptor(processIdentifier: process.pid)
                    try ApplicationError.checkCancellation()
                    let result =
                        switch deadline {
                        case let limit? where ContinuousClock.now >= limit: throw ApplicationError.deadlineExpired
                        default: withExtendedLifetime(target) { unsafe AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompting) }
                        }
                    let access: Permission.Status =
                        switch result {
                        case noErr: .granted
                        case OSStatus(errAEEventNotPermitted): .denied
                        case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
                        case let status: throw ApplicationError(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
                        }
                    try requireLive()
                    return Permission.appleEvents.restricting(access)
                })
        }
        defer { worker.cancel() }
        return try await NSAppleEventDescriptor.withDeadline(deadline, outcome.value)
    }
}
