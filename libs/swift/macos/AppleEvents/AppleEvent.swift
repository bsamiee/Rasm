internal import Carbon.OpenScripting
public import CoreServices.AE
internal import Dispatch
public import Errors
public import Foundation
internal import Processes
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue = DispatchSerialQueue(label: "AppleEvents")

private enum FailureOrigin: Sendable {
    case transport
    case reply
}

private final class PendingEvent: Sendable {
    private let slot: Mutex<NSAppleEventDescriptor?>

    init(_ event: sending NSAppleEventDescriptor) {
        slot = Mutex(event)
    }

    func take() -> sending NSAppleEventDescriptor? {
        slot.withLock { held in held.take() }
    }
}

private struct SendGate<Value: Sendable>: ~Copyable {
    var cancelled = false
    var continuation: Continuation<Value, DomainError<AppleEventReason>>?
    var worker: Task<Void, Never>?
}

private struct CancelledSend<Value: Sendable>: ~Copyable {
    let worker: Task<Void, Never>?
    let continuation: Continuation<Value, DomainError<AppleEventReason>>?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAppleEventDescriptor {
    private static let automationSettings: URL = {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.settings.PrivacySecurity.extension"
        components.queryItems = [URLQueryItem(name: "Privacy_Automation", value: nil)]
        return components.url ?? URL(filePath: "/System/Applications/System Settings.app")
    }()

    public static func event(class eventClass: AEEventClass, id eventID: AEEventID, target: NSAppleEventDescriptor?) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: eventClass,
            eventID: eventID,
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID),
        )
    }

    static func makeList(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let list = Self.list()
        for item in items { list.insert(item, at: 0) }
        return list
    }

    static func makeRecord(_ entries: some Sequence<(AEKeyword, NSAppleEventDescriptor)>) -> NSAppleEventDescriptor {
        let record = Self.record()
        for (keyword, descriptor) in entries { record.setDescriptor(descriptor, forKeyword: keyword) }
        return record
    }

    static func makeEvent(
        class eventClass: AEEventClass,
        id eventID: AEEventID,
        target: NSAppleEventDescriptor,
        parameters: [(AEKeyword, NSAppleEventDescriptor)],
    ) -> NSAppleEventDescriptor {
        let descriptor = event(class: eventClass, id: eventID, target: target)
        for (keyword, value) in parameters { descriptor.setDescriptor(value, forKeyword: keyword) }
        return descriptor
    }

    static func specifier(_ desired: DescType, form: AppleEventValue.KeyForm, key: NSAppleEventDescriptor, in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let entries: [(AEKeyword, NSAppleEventDescriptor)] = [
            (AEKeyword(keyAEDesiredClass), NSAppleEventDescriptor(typeCode: desired)),
            (AEKeyword(keyAEContainer), container),
            (AEKeyword(keyAEKeyForm), NSAppleEventDescriptor(enumCode: form.code)),
            (AEKeyword(keyAEKeyData), key),
        ]
        return makeRecord(entries).coerce(toDescriptorType: DescType(typeObjectSpecifier))
    }

    private func failureSubject() -> String {
        let code = (UInt64(eventClass) << 32 | UInt64(eventID)).codeString
        let address = attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        let pid: pid_t? = address.flatMap { address in
            address.descriptorType == DescType(typeKernelProcessID) && address.data.count == MemoryLayout<pid_t>.size ? address.data.bytes.load(fromByteOffset: 0, as: pid_t.self) : nil
        }
        return pid.flatMap(ProcessInstance.name(of:)).map { name in "\(code) (\(name))" } ?? code
    }

    private func classifyError(
        subject: String,
        status: OSStatus,
        origin: FailureOrigin,
        reply: NSAppleEventDescriptor?,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)?,
    ) -> DomainError<AppleEventReason> {
        let reason: AppleEventReason =
            switch (status, origin) {
                case (OSStatus(errAEEventNotPermitted), _), (OSStatus(errAEEventWouldRequireUserConsent), _):
                    .notPermitted(
                        AppleEventStatus(
                            attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
                                .map { address in unsafe AEDeterminePermissionToAutomateTarget(address.aeDesc, eventClass, eventID, false) }
                                .flatMap { decided in decided == OSStatus(errAEEventWouldRequireUserConsent) ? decided : nil } ?? status
                        ),
                        settings: Self.automationSettings,
                    )
                case (OSStatus(procNotFound), _), (OSStatus(errAETargetAddressNotPermitted), _):
                    .undelivered(AppleEventStatus(status))
                case (OSStatus(errAEWaitCanceled), .transport), (OSStatus(errAETimeout), .transport), (OSStatus(connectionInvalid), .transport):
                    .unanswered(AppleEventStatus(status))
                default:
                    .replied(
                        AppleEventStatus(status),
                        message: (reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                        offending: formatOffending.flatMap { format in reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) },
                    )
            }
        return DomainError<AppleEventReason>(subject: subject, reason: reason)
    }

    private static func executeSend<Value: Sendable>(
        _ pending: PendingEvent,
        subject: String,
        timeout: TimeInterval,
        options: SendOptions,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)?,
        reading: @Sendable (NSAppleEventDescriptor) -> Value,
    ) -> Result<Value, DomainError<AppleEventReason>> {
        guard !Task.isCancelled, let event = pending.take() else {
            return .failure(DomainError<AppleEventReason>(subject: subject, reason: .cancelled))
        }
        do {
            let reply = try event.sendEvent(options: options, timeout: timeout)
            let status = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr
            return status == noErr
                ? .success(reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null()))
                : .failure(event.classifyError(subject: subject, status: status, origin: .reply, reply: reply, formatOffending: formatOffending))
        } catch {
            let status = OSStatus(truncatingIfNeeded: (error as NSError).code)
            return .failure(event.classifyError(subject: subject, status: status, origin: .transport, reply: nil, formatOffending: formatOffending))
        }
    }

    public static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor,
        within deadline: Duration? = nil,
        options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value,
    ) async throws(DomainError<AppleEventReason>) -> Value {
        let subject = event.failureSubject()
        guard !Task.isCancelled else { throw DomainError<AppleEventReason>(subject: subject, reason: .cancelled) }
        let timeout: TimeInterval = deadline.map { duration in max(duration / .seconds(1), 0) } ?? NSAppleEventTimeOutDefault
        let pending = PendingEvent(event)
        let gate = Mutex(SendGate<Value>())
        return try await withTaskCancellationHandler { () async throws(DomainError<AppleEventReason>) -> Value in
            try await withContinuation(of: Value.self, throwing: DomainError<AppleEventReason>.self) { continuation in
                var slot: Continuation<Value, DomainError<AppleEventReason>>? = consume continuation
                let cancelled: Continuation<Value, DomainError<AppleEventReason>>? = gate.withLock { state in
                    if state.cancelled { return slot.take() }
                    state.continuation = slot.take()
                    state.worker = Task(executorPreference: appleEventQueue) {
                        let outcome = executeSend(
                            pending,
                            subject: subject,
                            timeout: timeout,
                            options: options,
                            formatOffending: formatOffending,
                            reading: reading,
                        )
                        let waiter = gate.withLock { state in state.continuation.take() }
                        waiter?.resume(with: outcome)
                    }
                    return nil
                }
                cancelled?.resume(throwing: DomainError<AppleEventReason>(subject: subject, reason: .cancelled))
            }
        } onCancel: {
            let cancelled: CancelledSend<Value> = gate.withLock { state in
                state.cancelled = true
                return CancelledSend(worker: state.worker.take(), continuation: state.continuation.take())
            }
            cancelled.worker?.cancel()
            cancelled.continuation?.resume(throwing: DomainError<AppleEventReason>(subject: subject, reason: .cancelled))
        }
    }

    @concurrent
    public func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
