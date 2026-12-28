internal import Carbon.OpenScripting
internal import Concurrency
public import CoreServices.AE
internal import Encoding
package import Foundation
public import Privacy
internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger where Self: UnsignedInteger {
    init?(codeString text: String) {
        let width = Self.bitWidth / 8
        let hex = text.hasPrefix("0x") && text.utf8.count == 2 + 2 * width && text.dropFirst(2).allSatisfy(\.isHexDigit) ? text.dropFirst(2) : nil
        let characters = text.unicodeScalars.count == width ? text.data(using: .macOSRoman).map { data in Substring(data.hexEncodedString()) } : nil
        self.init(hex ?? characters ?? "", radix: 16)
    }

    var codeString: String {
        let bytes = stride(from: Self.bitWidth - 8, through: 0, by: -8).map { shift in UInt8(truncatingIfNeeded: self >> shift) }
        return (bytes.contains { byte in byte < 0x20 || byte == 0x7F } ? nil : String(bytes: bytes, encoding: .macOSRoman)) ?? "0x" + bytes.hexEncodedString(uppercase: true)
    }
}

extension UInt64 { init(eventClass: AEEventClass, eventID: AEEventID) { self = UInt64(eventClass) << 32 | UInt64(eventID) } }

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
        _ deadline: ContinuousClock.Instant?, _ operation: @escaping @Sendable () async throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        switch deadline {
        case nil: try await operation()
        case let deadline?:
            switch try await Task.withDeadline(in: ContinuousClock.now.duration(to: deadline), clock: ContinuousClock(), operation) {
            case let value? where ContinuousClock.now < deadline: value
            case .some, nil: throw .unanswered(AppleEventStatus(OSStatus(errAETimeout)))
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
        let worker = Task(executorPreference: blockingCalls) {
            outcome.resolve(
                with: Result { () throws(ApplicationError) -> Value in
                    try ApplicationError.checkCancellation()
                    let timeout: TimeInterval =
                        switch (application.isAlive, deadline.map { ContinuousClock.now.duration(to: $0) }) {
                        case (false, _): throw .notRunning
                        case (true, nil): NSAppleEventTimeOutDefault
                        case (true, let remaining?) where remaining > .zero: remaining / .seconds(1)
                        case (true, .some): throw .unanswered(AppleEventStatus(OSStatus(errAETimeout)))
                        }
                    let reply = try ApplicationError.catching { try event.sendEvent(options: options, timeout: timeout) }
                    return switch reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr {
                    case noErr: try reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
                    case let status:
                        throw .replied(
                            AppleEventStatus(status),
                            message: (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                            offending: formatOffending.flatMap { format in reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) })
                    }
                })
        }
        return try await withTaskCancellationHandler { () async throws(ApplicationError) in
            try await withDeadline(deadline, outcome.value)
        } onCancel: {
            worker.cancel()
        }
    }
}

extension RunningApplication {
    public func automationStatus(
        eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompting: Bool = false
    ) async throws(ApplicationError) -> Permission.Status {
        try await blocking { () throws(ApplicationError) in
            let target = isAlive ? NSAppleEventDescriptor(processIdentifier: process.pid) : nil
            let access: Permission.Status =
                switch target.map({ target in unsafe AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompting) }) {
                case noErr?: .granted
                case OSStatus(errAEEventNotPermitted)?: .denied
                case OSStatus(errAEEventWouldRequireUserConsent)?: .notDetermined
                case let status?: throw ApplicationError(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
                case nil: throw .notRunning
                }
            return Permission.appleEvents.restricting(access)
        }
    }
}
