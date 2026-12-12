internal import Carbon.OpenScripting
package import CoreServices.AE
internal import Dispatch
internal import Encoding
package import Errors
package import Foundation
internal import Processes

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue = DispatchSerialQueue(label: "AppleEvents")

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
        record(
            [
                (AEKeyword(keyAEDesiredClass), NSAppleEventDescriptor(typeCode: desired)), (AEKeyword(keyAEContainer), container),
                (AEKeyword(keyAEKeyForm), NSAppleEventDescriptor(enumCode: form.code)), (AEKeyword(keyAEKeyData), key)
            ], as: DescType(typeObjectSpecifier))
    }

    private func keyed(_ fields: some Sequence<(AEKeyword, NSAppleEventDescriptor)>, attributes: some Sequence<(AEKeyword, NSAppleEventDescriptor)> = []) -> Self {
        fields.forEach { keyword, descriptor in setDescriptor(descriptor, forKeyword: keyword) }
        attributes.forEach { keyword, descriptor in setAttribute(descriptor, forKeyword: keyword) }
        return self
    }

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor, within deadline: Duration? = nil, options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
        formatOffending: @escaping @Sendable (NSAppleEventDescriptor) -> String? = \.stringValue, reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value
    ) async throws(DomainError<AppleEventReason>) -> Value {
        let code = UInt64(eventClass: event.eventClass, eventID: event.eventID).codeString
        let address = event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        let process = address.flatMap { address in address.data.bytes.loadUnaligned(fromByteOffset: address.descriptorType == DescType(typeKernelProcessID) ? 0 : nil, as: pid_t.self) }
        let subject = process.flatMap(ProcessInstance.name(of:)).map { name in "\(code) (\(name))" } ?? code
        let timeout = deadline.map { duration in max(duration / .seconds(1), 0) } ?? NSAppleEventTimeOutDefault
        try DomainError<AppleEventReason>.catching(subject: subject) { try Task.checkCancellation() }
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Value, DomainError<AppleEventReason>>.self)
        let worker = Task(executorPreference: appleEventQueue) {
            outcome.yield(
                Result { () throws(DomainError<AppleEventReason>) -> Value in
                    try DomainError<AppleEventReason>.catching(subject: subject) { try Task.checkCancellation() }
                    let (status, reply): (OSStatus, NSAppleEventDescriptor?) =
                        switch Result(catching: { try event.sendEvent(options: options, timeout: timeout) }) {
                        case .success(let reply): (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr, reply)
                        case .failure(let error): (OSStatus(truncatingIfNeeded: (error as NSError).code), nil)
                        }
                    let undetermined = OSStatus(errAEEventWouldRequireUserConsent)
                    return switch (status, reply) {
                    case (noErr, let reply?): reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
                    case (OSStatus(errAEEventNotPermitted), _), (undetermined, _):
                        throw .init(
                            subject: subject,
                            reason: .notPermitted(
                                AppleEventStatus(
                                    address.map { address in unsafe AEDeterminePermissionToAutomateTarget(address.aeDesc, event.eventClass, event.eventID, false) } == undetermined
                                        ? undetermined : status), settings: AppleEventReason.automationSettings))
                    case (OSStatus(procNotFound), _), (OSStatus(errAETargetAddressNotPermitted), _): throw .init(subject: subject, reason: .undelivered(AppleEventStatus(status)))
                    case (OSStatus(errAEWaitCanceled), nil), (OSStatus(errAETimeout), nil), (OSStatus(connectionInvalid), nil):
                        throw .init(subject: subject, reason: .unanswered(AppleEventStatus(status)))
                    default:
                        throw .init(
                            subject: subject,
                            reason: .replied(
                                AppleEventStatus(status),
                                message: (reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                                offending: reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(formatOffending)))
                    }
                })
        }
        outcome.onTermination = { _ in worker.cancel() }
        return try await (outcomes.first { _ in true } ?? .failure(.init(subject: subject, reason: .cancelled))).get()
    }

    @concurrent package func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
