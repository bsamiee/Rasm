internal import AppKit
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
        making makeEvent: sending @escaping () throws(ApplicationError) -> NSAppleEventDescriptor, interrupted: (_ isCancelled: Bool) -> ApplicationError = { $0 ? .cancelled : .deadlineExpired },
        _ call: @escaping @Sendable (NSAppleEventDescriptor, TimeInterval) throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        let outcome = Deferred<Value, ApplicationError>()
        let dispatch = Mutex(Self.queued)
        var builder = Disconnected(Optional(makeEvent))
        func interruption() -> ApplicationError {
            let admitted = dispatch.withLock { state in
                state.abandon()
                return state == .admitted
            }
            let cancelled = Task.isCancelled
            return admitted ? interrupted(cancelled) : cancelled ? .cancelled : .deadlineExpired
        }
        return try await withTaskCancellationHandler { () async throws(ApplicationError) -> Value in
            try ApplicationError.checkDeadline(deadline, clock: clock)
            let build = builder.exchange(newValue: nil)
            let worker = Task(executorPreference: blockingCalls) {
                outcome.resolve(
                    with: Result { () throws(ApplicationError) in
                        try ApplicationError.checkDeadline(deadline, clock: clock)
                        try requireLive()
                        try ApplicationError.checkDeadline(deadline, clock: clock)
                        try ApplicationError.require(dispatch.withLock { $0 == .queued }, .cancelled)
                        let event = try ApplicationError.require(build, or: .cancelled)()
                        try requireLive()
                        let timeout = try dispatch.withLock { state throws(ApplicationError) in try state.admit(by: deadline, clock: clock) }
                        return try call(event, timeout)
                    })
            }
            defer { worker.cancel() }
            do throws(ApplicationError) { return try await NSAppleEventDescriptor.withDeadline(deadline, clock: clock, expiring: interruption, outcome.value) } catch .cancelled where Task.isCancelled
            { throw interruption() }
        } onCancel: {
            dispatch.withLock { $0.abandon() }
        }
    }

    mutating func admit<C: Clock<Duration>>(by deadline: C.Instant?, clock: C) throws(ApplicationError) -> TimeInterval {
        try ApplicationError.require(self == .queued, .cancelled)
        try ApplicationError.checkCancellation()
        let timeout =
            try deadline.map { instant throws(ApplicationError) in
                let remaining = clock.now.duration(to: instant)
                try ApplicationError.require(remaining > .zero, .deadlineExpired)
                return remaining / .seconds(1)
            } ?? NSAppleEventTimeOutDefault
        self = .admitted
        return timeout
    }

    mutating func abandon() { self = self == .queued ? .abandoned : self }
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
        try ApplicationError.require(Set(lazy.map(\.0)).count == count, .encodingFailed)
        return self
    }
}

extension NSAppleEventDescriptor {
    package static func event(
        class eventClass: AEEventClass, id eventID: AEEventID, target: NSAppleEventDescriptor?, parameters: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = [],
        attributes: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = []
    ) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: eventClass, eventID: eventID, targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        parameters.forEach { keyword, value in event.setParam(value, forKeyword: keyword) }
        attributes.forEach { keyword, value in event.setAttribute(value, forKeyword: keyword) }
        return event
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
                let reply = try ApplicationError.catching(event.sendEvent(options: options, timeout: timeout), as: ApplicationError.init(sending:))
                try ApplicationError.checkCancellation()
                return try reply.answer(formatOffending: formatOffending, reading: reading)
            })
    }

    static func list(_ items: some Sequence<NSAppleEventDescriptor>) -> NSAppleEventDescriptor {
        let list = Self.list()
        items.forEach { list.insert($0, at: 0) }
        return list
    }

    static func record(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, as type: DescType) -> NSAppleEventDescriptor? {
        let record = Self.record()
        fields.forEach { keyword, value in record.setDescriptor(value, forKeyword: keyword) }
        return type == record.descriptorType ? record : record.coerce(toDescriptorType: type)
    }

    static func specifier(_ desired: DescType, form: AppleEventValue.KeyForm, key: NSAppleEventDescriptor, in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        withExtendedLifetime((container, key)) { () -> NSAppleEventDescriptor? in
            switch unsafe (container.aeDesc?.pointee, key.aeDesc?.pointee) {
            case (var parent?, var data?):
                var specifier = unsafe AEDesc()
                let status = unsafe CreateObjSpecifier(desired, &parent, form.code, &data, false, &specifier)
                return unsafe status == OSErr(noErr) ? NSAppleEventDescriptor(aeDescNoCopy: &specifier) : nil
            case (nil, _), (_, nil): return nil
            }
        }
    }

    static func withDeadline<Value: Sendable, C: Clock<Duration>>(
        _ deadline: C.Instant?, clock: C = ContinuousClock(), expiring: () -> ApplicationError = { .deadlineExpired }, _ operation: @escaping @Sendable () async throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        let value =
            switch deadline {
            case nil: try await operation()
            case let deadline?: try await Task.withDeadline(at: deadline, clock: clock, or: expiring(), operation)
            }
        try ApplicationError.checkDeadline(deadline, clock: clock, or: expiring())
        return value
    }

    func answer<Value>(formatOffending: ((NSAppleEventDescriptor) -> String?)? = nil, reading: (NSAppleEventDescriptor) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
        let status =
            try paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)).map { descriptor throws(ApplicationError) in
                let code: OSStatus? =
                    switch descriptor.scalarValue() {
                    case .number(let number)?: OSStatus(exactly: number)
                    case .text(let text)?: OSStatus(text)
                    default: nil
                    }
                return try ApplicationError.require(code, or: .invalidReply)
            } ?? noErr
        return switch status {
        case noErr: try reading(paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
        default:
            throw .replied(
                AppleEventStatus(status), message: paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue ?? paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage))?.stringValue,
                offending: formatOffending.flatMap { format in paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) })
        }
    }
}

extension AppleEventStatus {
    var automationRefusal: Permission.Status? {
        switch code {
        case OSStatus(errAEEventNotPermitted): .denied
        case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
        default: nil
        }
    }
}

extension ApplicationError {
    init(appleEvent status: AppleEventStatus) {
        self =
            switch status.code {
            case _ where status.automationRefusal != nil: .notPermitted(status)
            case OSStatus(procNotFound), OSStatus(errAETargetAddressNotPermitted): .undelivered(status)
            case OSStatus(errAEWaitCanceled), OSStatus(errAETimeout), OSStatus(connectionInvalid): .unanswered(status)
            default: .osa(status)
            }
    }

    init(sending error: any Error) { self.init(error) { status, cause in Self(appleEvent: AppleEventStatus(status, cause: cause.userInfo.isEmpty ? nil : cause)) } }
}

extension Permission.Status {
    init(automation code: OSStatus) throws(ApplicationError) {
        let status = AppleEventStatus(code)
        self = try code == noErr ? .granted : ApplicationError.require(status.automationRefusal, or: .init(appleEvent: status))
    }

    package func requireAutomation() throws(ApplicationError) {
        let refusal: ApplicationError? =
            switch self {
            case .granted: nil
            case .denied, .restricted: .notPermitted(AppleEventStatus(OSStatus(errAEEventNotPermitted)))
            case .notDetermined, .awaitingApproval, .indeterminate, .limited: .notPermitted(AppleEventStatus(OSStatus(errAEEventWouldRequireUserConsent)))
            case .unavailable: .system(.notSupported)
            }
        try refusal?.raise()
    }
}

extension RunningApplication {
    public var automation: Permission {
        .appleEvents(
            to: application.bundleIdentifier ?? displayName, reading: .awaited { await Result { () async throws(ApplicationError) in try await automationStatus() }.success ?? .unavailable },
            request: { () async throws(PrivacyError) in
                do throws(ApplicationError) { _ = try await automationStatus(prompting: true) } catch .cancelled { throw .cancelled } catch { throw .request(error as NSError) }
            })
    }

    public func automationStatus(
        eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> Permission.Status {
        try await EventDispatch.perform(
            by: deadline, requiringLive: requireLive, making: { [pid = process.pid] () throws(ApplicationError) in NSAppleEventDescriptor(processIdentifier: pid) },
            { target, _ throws(ApplicationError) in
                let status = try withExtendedLifetime(target) { () throws(ApplicationError) in
                    let address = try unsafe ApplicationError.require(target.aeDesc, or: .encodingFailed)
                    return unsafe AEDeterminePermissionToAutomateTarget(address, eventClass, eventID, prompting)
                }
                let access = try Permission.Status(automation: status)
                try requireLive()
                return access
            })
    }
}
