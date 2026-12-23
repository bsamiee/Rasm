internal import Carbon.OpenScripting
public import CoreServices.AE
internal import Dispatch
internal import Encoding
public import Foundation
public import Privacy
internal import Processes

// --- [VALUES] --------------------------------------------------------------------------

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

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor, within deadline: Duration? = nil, options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil, reading: @escaping @Sendable (NSAppleEventDescriptor) throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        let expires = deadline.map { duration in ContinuousClock.now.advanced(by: duration) }
        try ApplicationError.catching { try Task.checkCancellation() }
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Value, ApplicationError>.self, bufferingPolicy: .bufferingOldest(1))
        let worker = Task(executorPreference: appleEventQueue) {
            defer { outcome.finish() }
            outcome.yield(
                Result { () throws(ApplicationError) -> Value in
                    try ApplicationError.catching { try Task.checkCancellation() }
                    let timeout: TimeInterval =
                        switch expires.map({ instant in ContinuousClock.now.duration(to: instant) }) {
                        case nil: NSAppleEventTimeOutDefault
                        case let remaining? where remaining > .zero: remaining / .seconds(1)
                        case .some: throw .init(.unanswered(AppleEventStatus(OSStatus(errAETimeout))))
                        }
                    let reply = try ApplicationError.catching { try event.sendEvent(options: options, timeout: timeout) }
                    return switch reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr {
                    case noErr: try reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())
                    case let status:
                        throw .init(
                            .replied(
                                AppleEventStatus(status),
                                message: (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                                offending: formatOffending.flatMap { format in reply.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) }))
                    }
                })
        }
        outcome.onTermination = { _ in worker.cancel() }
        return try await (outcomes.first { _ in true } ?? .failure(.init(.cancelled))).get()
    }

    @concurrent public func automationStatus(
        eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompting: Bool = false
    ) async throws(ApplicationError) -> Permission.Status {
        try await withTaskExecutorPreference(appleEventQueue) { () throws(ApplicationError) -> Permission.Status in
            try ApplicationError.catching { try Task.checkCancellation() }
            let access: Permission.Status =
                switch unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, prompting) {
                case noErr: .granted
                case OSStatus(errAEEventNotPermitted): .denied
                case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
                case let status: throw ApplicationError(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
                }
            return Permission.appleEvents.restricting(access)
        }
    }
}

extension RunningApplication {
    public func automationStatus(
        eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompting: Bool = false
    ) async throws(ApplicationError) -> Permission.Status {
        switch isAlive {
        case true: try await NSAppleEventDescriptor(processIdentifier: process.pid).automationStatus(eventClass: eventClass, eventID: eventID, prompting: prompting)
        case false: throw .init(.notRunning)
        }
    }
}
