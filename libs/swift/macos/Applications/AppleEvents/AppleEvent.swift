internal import Carbon.OpenScripting
package import CoreServices.AE
internal import Dispatch
package import Encoding
package import Foundation
internal import Processes

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue = DispatchConcurrentQueue(label: "Applications.AppleEvents")

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger where Self: UnsignedInteger {
    init?(codeString text: String) {
        let width = Self.bitWidth / 8
        let hex = text.hasPrefix("0x") && text.utf8.count == 2 + 2 * width && text.dropFirst(2).allSatisfy(\.isHexDigit) ? text.dropFirst(2) : nil
        let characters = text.unicodeScalars.count == width ? text.data(using: .macOSRoman).map { data in Substring(Hex.encode(data)) } : nil
        self.init(hex ?? characters ?? "", radix: 16)
    }

    var codeString: String {
        let bytes = stride(from: Self.bitWidth - 8, through: 0, by: -8).map { shift in UInt8(truncatingIfNeeded: self >> shift) }
        return (bytes.contains { byte in byte < 0x20 || byte == 0x7F } ? nil : String(bytes: bytes, encoding: .macOSRoman)) ?? "0x" + Hex.encode(bytes, letterCase: .upper)
    }
}

extension UInt64 { init(eventClass: AEEventClass, eventID: AEEventID) { self = UInt64(eventClass) << 32 | UInt64(eventID) } }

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

    private func keyed(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, attributes: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = []) -> Self {
        fields.forEach { keyword, descriptor in setDescriptor(descriptor, forKeyword: keyword) }
        attributes.forEach { keyword, descriptor in setAttribute(descriptor, forKeyword: keyword) }
        return self
    }

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor, within deadline: Duration? = nil, options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil, reading: @escaping @Sendable (NSAppleEventDescriptor) throws(DomainError<AppleEventReason>) -> Value
    ) async throws(DomainError<AppleEventReason>) -> Value {
        let code = UInt64(eventClass: event.eventClass, eventID: event.eventID).codeString
        let address = event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        let process = address.flatMap { address in
            let data = address.data
            let matchesPID = address.descriptorType == DescType(typeKernelProcessID) && data.count == MemoryLayout<pid_t>.size
            return data.bytes.loadUnaligned(fromByteOffset: matchesPID ? 0 : nil, as: pid_t.self)
        }
        let subject = process.flatMap(ProcessInstance.name(of:)).map { name in "\(code) (\(name))" } ?? code
        let expires = deadline.map { duration in ContinuousClock.now.advanced(by: duration) }
        try DomainError<AppleEventReason>.catching(subject: subject) { try Task.checkCancellation() }
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Value, DomainError<AppleEventReason>>.self, bufferingPolicy: .bufferingOldest(1))
        let worker = Task(executorPreference: appleEventQueue) {
            defer { outcome.finish() }
            outcome.yield(
                Result { () throws(DomainError<AppleEventReason>) -> Value in
                    try DomainError<AppleEventReason>.catching(subject: subject) { try Task.checkCancellation() }
                    let timeout: TimeInterval =
                        switch expires.map({ instant in ContinuousClock.now.duration(to: instant) }) {
                        case nil: NSAppleEventTimeOutDefault
                        case let remaining? where remaining > .zero: remaining / .seconds(1)
                        case .some: throw .init(subject: subject, reason: .unanswered(AppleEventStatus(OSStatus(errAETimeout))))
                        }
                    let reply = try DomainError<AppleEventReason>.catching(
                        subject: subject,
                        as: { error in
                            let native = error as NSError
                            return switch (native.domain, OSStatus(exactly: native.code)) {
                            case (NSOSStatusErrorDomain, let code?):
                                switch code {
                                case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): .notPermitted(AppleEventStatus(code), settings: AppleEventReason.automationSettings)
                                case OSStatus(procNotFound), OSStatus(errAETargetAddressNotPermitted): .undelivered(AppleEventStatus(code))
                                case OSStatus(errAEWaitCanceled), OSStatus(errAETimeout), OSStatus(connectionInvalid): .unanswered(AppleEventStatus(code))
                                default: .osa(AppleEventStatus(code))
                                }
                            default: .foundation(native)
                            }
                        }
                    ) { try event.sendEvent(options: options, timeout: timeout) }
                    return switch reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr {
                    case noErr: try reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
                    case let status:
                        throw .init(
                            subject: subject,
                            reason: .replied(
                                AppleEventStatus(status),
                                message: (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                                offending: formatOffending.flatMap { format in reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) }))
                    }
                })
        }
        outcome.onTermination = { _ in worker.cancel() }
        return try await (outcomes.first { _ in true } ?? .failure(.init(subject: subject, reason: .cancelled))).get()
    }

    @concurrent package func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { Task.isCancelled ? OSStatus(errAEWaitCanceled) : unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
