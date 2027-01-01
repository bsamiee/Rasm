internal import Carbon.OpenScripting
internal import Concurrency
public import CoreServices.AE
internal import Darwin
internal import Encoding
package import Foundation
public import Privacy
internal import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

enum EventDispatch: Sendable {
    case queued
    case admitted
    case abandoned

    static func perform<Value: Sendable, C: Clock<Duration>>(
        by deadline: C.Instant?, clock: C = ContinuousClock(), requiringLive requireLive: @escaping @Sendable () throws(ApplicationError) -> Void,
        making makeEvent: sending @escaping () throws(ApplicationError) -> NSAppleEventDescriptor,
        interrupted: @escaping @Sendable (_ isCancelled: Bool) -> ApplicationError = { isCancelled in isCancelled ? .cancelled : .deadlineExpired },
        _ call: @escaping @Sendable (NSAppleEventDescriptor, TimeInterval) throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        let outcome = Deferred<Value, ApplicationError>()
        let dispatch = Mutex(Self.queued)
        let builder = Mutex(makeEvent)
        return try await withTaskCancellationHandler { () async throws(ApplicationError) -> Value in
            try ApplicationError.checkDeadline(deadline, clock: clock)
            let worker = Task(executorPreference: blockingCalls) {
                outcome.resolve(
                    with: Result { () throws(ApplicationError) in
                        try ApplicationError.require(dispatch.withLock { $0 == .queued }, .cancelled)
                        try ApplicationError.checkDeadline(deadline, clock: clock)
                        try requireLive()
                        let event = try builder.withLock { build throws(ApplicationError) in try build() }
                        try requireLive()
                        let timeout = try dispatch.withLock { state throws(ApplicationError) in try state.admit(by: deadline, clock: clock) }
                        return try call(event, timeout)
                    })
            }
            defer { worker.cancel() }
            let expiry = { () -> ApplicationError in dispatch.withLock { $0.interruption(afterAdmission: interrupted) } }
            do throws(ApplicationError) { return try await NSAppleEventDescriptor.withDeadline(deadline, clock: clock, expiring: expiry, outcome.value) } catch .cancelled { throw expiry() }
        } onCancel: {
            dispatch.withLock { $0.abandon() }
        }
    }

    mutating func admit<C: Clock<Duration>>(by deadline: C.Instant?, clock: C) throws(ApplicationError) -> TimeInterval {
        try ApplicationError.require(self == .queued, .cancelled)
        try ApplicationError.checkCancellation()
        let remaining = deadline.map { clock.now.duration(to: $0) }
        try ApplicationError.require(remaining.map { $0 > .zero } ?? true, .deadlineExpired)
        self = .admitted
        return remaining.map { $0 / .seconds(1) } ?? NSAppleEventTimeOutDefault
    }

    mutating func abandon() { self = self == .queued ? .abandoned : self }

    mutating func interruption(afterAdmission: (_ isCancelled: Bool) -> ApplicationError) -> ApplicationError {
        abandon()
        return self == .admitted ? afterAdmission(Task.isCancelled) : Task.isCancelled ? .cancelled : .deadlineExpired
    }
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

    package static func send<Value: Sendable>(
        making makeEvent: sending @escaping (pid_t) throws(ApplicationError) -> NSAppleEventDescriptor, to application: RunningApplication, by deadline: ContinuousClock.Instant?,
        options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))], formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        try await EventDispatch.perform(
            by: deadline, requiringLive: application.requireLive, making: { [pid = application.process.pid] () throws(ApplicationError) in try makeEvent(pid) },
            interrupted: { isCancelled in .unanswered(AppleEventStatus(OSStatus(isCancelled ? errAEWaitCanceled : errAETimeout))) },
            { event, timeout throws(ApplicationError) in
                try ApplicationError.catching(event.sendEvent(options: options, timeout: timeout), as: ApplicationError.init(sending:)).answer(formatOffending: formatOffending, reading: reading)
            })
    }

    static func list(_ items: some Sequence<NSAppleEventDescriptor>) -> NSAppleEventDescriptor {
        let list = Self.list()
        items.forEach { list.insert($0, at: 0) }
        return list
    }

    static func record(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, as type: DescType) -> NSAppleEventDescriptor? { Self.record().keyed(fields).coerce(toDescriptorType: type) }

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

    static func withDeadline<Value: Sendable, C: Clock<Duration>>(
        _ deadline: C.Instant?, clock: C = ContinuousClock(), expiring: () -> ApplicationError = { .deadlineExpired }, _ operation: @escaping @Sendable () async throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        switch deadline {
        case nil: try await operation()
        case let deadline?:
            switch try await Task.withDeadline(at: deadline, clock: clock, operation) {
            case let value? where clock.now < deadline: value
            case .some, nil: throw expiring()
            }
        }
    }

    func answer<Value>(formatOffending: ((NSAppleEventDescriptor) -> String?)? = nil, reading: (NSAppleEventDescriptor) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
        let reported = paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))
        let status = reported.flatMap { descriptor -> OSStatus? in
            let integer = DescType(typeSInt32)
            let code = descriptor.coerce(toDescriptorType: integer)
            let exact =
                descriptor.descriptorType == integer || descriptor.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint)).flatMap { OSStatus(exactly: $0.doubleValue) } == code?.int32Value
            return exact && code?.data.count == MemoryLayout<OSStatus>.size ? code?.int32Value : nil
        }
        return switch (reported, status) {
        case (nil, _), (_, noErr?): try reading(paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
        case (_?, nil): throw .invalidReply
        case (_, let status?):
            throw .replied(
                AppleEventStatus(status), message: (paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                offending: formatOffending.flatMap { format in paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) })
        }
    }

    private func keyed(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, attributes: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = []) -> Self {
        fields.forEach { keyword, descriptor in setDescriptor(descriptor, forKeyword: keyword) }
        attributes.forEach { keyword, descriptor in setAttribute(descriptor, forKeyword: keyword) }
        return self
    }
}

extension ApplicationError {
    init(appleEvent status: AppleEventStatus) {
        self =
            switch status.code {
            case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): .notPermitted(status)
            case OSStatus(procNotFound), OSStatus(errAETargetAddressNotPermitted): .undelivered(status)
            case OSStatus(errAEWaitCanceled), OSStatus(errAETimeout), OSStatus(connectionInvalid): .unanswered(status)
            default: .osa(status)
            }
    }

    init(sending error: any Error) { self.init(error) { status, cause in Self(appleEvent: AppleEventStatus(status, cause: cause.userInfo.isEmpty ? nil : cause)) } }
}

extension Permission.Status {
    init(automation status: OSStatus) throws(ApplicationError) {
        self =
            switch status {
            case noErr: .granted
            case OSStatus(errAEEventNotPermitted): .denied
            case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
            default: throw ApplicationError(appleEvent: AppleEventStatus(status))
            }
    }

    package func requireAutomation() throws(ApplicationError) {
        let refusal: ApplicationError? =
            switch self {
            case .granted: nil
            case .denied, .restricted: .notPermitted(AppleEventStatus(OSStatus(errAEEventNotPermitted)))
            case .notDetermined: .notPermitted(AppleEventStatus(OSStatus(errAEEventWouldRequireUserConsent)))
            case .unavailable: .system(.notSupported)
            }
        try refusal?.raise()
    }
}

extension RunningApplication {
    public func automationStatus(
        eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> Permission.Status {
        try await EventDispatch.perform(
            by: deadline, requiringLive: requireLive, making: { [pid = process.pid] () throws(ApplicationError) in NSAppleEventDescriptor(processIdentifier: pid) },
            { target, _ throws(ApplicationError) in
                let status = withExtendedLifetime(target) { unsafe AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompting) }
                let access = try Permission.Status(automation: status)
                try requireLive()
                return Permission.appleEvents.restricting(access)
            })
    }
}
