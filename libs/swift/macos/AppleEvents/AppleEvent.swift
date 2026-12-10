import Carbon.OpenScripting
import CoreServices.AE
import Dispatch
package import Foundation
import Processes
import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue = DispatchSerialQueue(label: "AppleEvents")

private actor AppleEventExecutor {
    private final class PendingEvent: Sendable {
        private let slot: Mutex<NSAppleEventDescriptor?>

        init(_ event: sending NSAppleEventDescriptor) {
            slot = Mutex(event)
        }

        func take() -> sending NSAppleEventDescriptor? {
            slot.withLock { held in held.take() }
        }
    }

    static let shared = AppleEventExecutor()

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe appleEventQueue.asUnownedSerialExecutor()
    }

    nonisolated func enqueue<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor,
        subject: String,
        timeout: TimeInterval,
        options: NSAppleEventDescriptor.SendOptions,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)?,
        reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value,
        deliver: AsyncStream<Result<Value, AppleEventError>>.Continuation,
    ) -> @Sendable () -> Void {
        let pending = PendingEvent(event)
        let worker = Task { [self] in
            let result = await send(
                pending,
                subject: subject,
                timeout: timeout,
                options: options,
                formatOffending: formatOffending,
                reading: reading,
            )
            deliver.yield(result)
            deliver.finish()
        }
        return {
            worker.cancel()
            deliver.finish()
        }
    }

    private func send<Value: Sendable>(
        _ pending: PendingEvent,
        subject: String,
        timeout: TimeInterval,
        options: NSAppleEventDescriptor.SendOptions,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)?,
        reading: @Sendable (NSAppleEventDescriptor) -> Value,
    ) -> Result<Value, AppleEventError> {
        guard !Task.isCancelled, let event = pending.take() else {
            return .failure(AppleEventError(subject: subject, reason: .cancelled))
        }
        do {
            let reply = try event.sendEvent(options: options, timeout: timeout)
            let status = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr
            return status == noErr
                ? .success(reading(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null()))
                : .failure(event.classifyError(subject: subject, status: status, thrown: false, reply: reply, formatOffending: formatOffending))
        } catch {
            let status = OSStatus(truncatingIfNeeded: (error as NSError).code)
            return .failure(event.classifyError(subject: subject, status: status, thrown: true, reply: nil, formatOffending: formatOffending))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAppleEventDescriptor {
    private static let automationSettings: URL = {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") else {
            preconditionFailure("Automation settings URL is malformed")
        }
        return settings
    }()

    package static func event(class eventClass: AEEventClass, id eventID: AEEventID, target: NSAppleEventDescriptor?) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: eventClass,
            eventID: eventID,
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID),
        )
    }

    static func specifier(_ desired: DescType, form: AppleEventValue.KeyForm, key: NSAppleEventDescriptor, in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let fields: KeyValuePairs<Int, NSAppleEventDescriptor> = [
            keyAEDesiredClass: NSAppleEventDescriptor(typeCode: desired),
            keyAEContainer: container,
            keyAEKeyForm: NSAppleEventDescriptor(enumCode: form.code),
            keyAEKeyData: key,
        ]
        return fields.reduce(into: Self.record()) { record, field in record.setDescriptor(field.value, forKeyword: AEKeyword(field.key)) }.coerce(toDescriptorType: DescType(typeObjectSpecifier))
    }

    private func failureSubject() -> String {
        let code = (UInt64(eventClass) << 32 | UInt64(eventID)).codeString
        let address = attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        let pid: pid_t? = address.flatMap { address in
            address.descriptorType == DescType(typeKernelProcessID) && address.data.count == MemoryLayout<pid_t>.size ? address.data.bytes.load(fromByteOffset: 0, as: pid_t.self) : nil
        }
        return pid.flatMap(ProcessInstance.name(of:)).map { name in "\(code) (\(name))" } ?? code
    }

    fileprivate func classifyError(
        subject: String,
        status: OSStatus,
        thrown: Bool,
        reply: NSAppleEventDescriptor?,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)?,
    ) -> AppleEventError {
        let reason: AppleEventError.Reason =
            switch (status, thrown) {
                case (OSStatus(errAEEventNotPermitted), _), (OSStatus(errAEEventWouldRequireUserConsent), _):
                    .notPermitted(
                        AppleEventError.Status(
                            attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
                                .map { address in unsafe AEDeterminePermissionToAutomateTarget(address.aeDesc, eventClass, eventID, false) }
                                .flatMap { decided in decided == OSStatus(errAEEventWouldRequireUserConsent) ? decided : nil } ?? status
                        ),
                        settings: Self.automationSettings,
                    )
                case (OSStatus(procNotFound), _), (OSStatus(errAETargetAddressNotPermitted), _):
                    .undelivered(AppleEventError.Status(status))
                case (OSStatus(errAEWaitCanceled), true), (OSStatus(errAETimeout), true), (OSStatus(connectionInvalid), true):
                    .unanswered(AppleEventError.Status(status))
                default:
                    .replied(
                        AppleEventError.Status(status),
                        message: (reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                        offending: formatOffending.flatMap { format in reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) },
                    )
            }
        return AppleEventError(subject: subject, reason: reason)
    }

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor,
        within deadline: Duration? = nil,
        options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value,
    ) async throws(AppleEventError) -> Value {
        let subject = event.failureSubject()
        guard !Task.isCancelled else { throw AppleEventError(subject: subject, reason: .cancelled) }
        let (replies, answer) = AsyncStream<Result<Value, AppleEventError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let timeout: TimeInterval = deadline.map { duration in max(duration / .seconds(1), 0) } ?? NSAppleEventTimeOutDefault
        let cancel = AppleEventExecutor.shared.enqueue(
            event,
            subject: subject,
            timeout: timeout,
            options: options,
            formatOffending: formatOffending,
            reading: reading,
            deliver: answer,
        )
        return try await withTaskCancellationHandler { () async throws(AppleEventError) -> Value in
            try (await replies.first { _ in true } ?? .failure(AppleEventError(subject: subject, reason: .cancelled))).get()
        } onCancel: {
            cancel()
        }
    }

    @concurrent
    package func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
