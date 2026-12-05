import Carbon.OpenScripting
import CoreServices
package import Foundation
import Processes

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue = DispatchQueue(label: "AppleEvents", attributes: .concurrent)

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

    private func classifyFailure(
        subject: String,
        status: OSStatus,
        thrown: Bool,
        reply: NSAppleEventDescriptor?,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)?,
    ) -> AppleEventFailure {
        let reason: AppleEventFailure.Reason =
            switch (status, thrown) {
                case (OSStatus(errAEEventNotPermitted), _), (OSStatus(errAEEventWouldRequireUserConsent), _):
                    .notPermitted(
                        AppleEventFailure.Status(
                            attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
                                .map { address in unsafe AEDeterminePermissionToAutomateTarget(address.aeDesc, eventClass, eventID, false) }
                                .flatMap { decided in decided == OSStatus(errAEEventWouldRequireUserConsent) ? decided : nil } ?? status
                        ),
                        settings: Self.automationSettings,
                    )
                case (OSStatus(procNotFound), _), (OSStatus(errAETargetAddressNotPermitted), _):
                    .undelivered(AppleEventFailure.Status(status))
                case (OSStatus(errAEWaitCanceled), true), (OSStatus(errAETimeout), true), (OSStatus(connectionInvalid), true):
                    .unanswered(AppleEventFailure.Status(status))
                default:
                    .replied(
                        AppleEventFailure.Status(status),
                        message: (reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue,
                        offending: formatOffending.flatMap { format in reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) },
                    )
            }
        return AppleEventFailure(subject: subject, reason: reason)
    }

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor,
        within deadline: Duration? = .seconds(120),
        options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))],
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value,
    ) async throws(AppleEventFailure) -> Value {
        let subject = event.failureSubject()
        guard !Task.isCancelled else { throw AppleEventFailure(subject: subject, reason: .cancelled) }
        let (replies, answer) = AsyncStream<Result<Value, AppleEventFailure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let timeout: TimeInterval = deadline.map { duration in max(duration / .seconds(1), 0) } ?? NSAppleEventTimeOutDefault
        let worker = Task(executorPreference: appleEventQueue) { [event] in
            guard !Task.isCancelled else {
                answer.finish()
                return
            }
            let reply: NSAppleEventDescriptor?
            let thrown: OSStatus?
            do {
                reply = try event.sendEvent(options: options, timeout: timeout)
                thrown = nil
            } catch {
                reply = nil
                thrown = OSStatus(truncatingIfNeeded: (error as NSError).code)
            }
            let status = thrown ?? reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr
            if status == noErr {
                answer.yield(.success(reading(reply?.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())))
            } else {
                answer.yield(.failure(event.classifyFailure(subject: subject, status: status, thrown: thrown != nil, reply: reply, formatOffending: formatOffending)))
            }
            answer.finish()
        }
        return try await withTaskCancellationHandler { () async throws(AppleEventFailure) -> Value in
            try (await replies.first { _ in true } ?? .failure(AppleEventFailure(subject: subject, reason: .cancelled))).get()
        } onCancel: {
            worker.cancel()
            answer.finish()
        }
    }

    @concurrent
    package func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
