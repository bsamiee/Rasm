import CAutomation
import Carbon.OpenScripting
import CoreServices
import Encoding
package import Foundation
import Privacy

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue: DispatchQueue = .init(label: "AppleEvents", attributes: .concurrent)

// --- [OPERATIONS] ----------------------------------------------------------------------

private func isUnconsented(_ code: OSStatus) -> Bool {
    code == OSStatus(errAEEventNotPermitted) || code == OSStatus(errAEEventWouldRequireUserConsent)
}

private func isUndelivered(_ code: OSStatus) -> Bool {
    code == OSStatus(procNotFound) || code == OSStatus(errAETargetAddressNotPermitted)
}

private func isUnanswered(_ code: OSStatus) -> Bool {
    code == OSStatus(errAEWaitCanceled) || code == OSStatus(errAETimeout) || code == OSStatus(connectionInvalid)
}

extension NSAppleEventDescriptor {
    package static let replyDeadline: Duration = .seconds(120)

    private func failureSubject() -> String {
        let code = (UInt64(eventClass) << 32 | UInt64(eventID)).codeString
        let address = attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        let pid: pid_t? = address.flatMap { address in
            address.descriptorType == DescType(typeKernelProcessID) && address.data.count == MemoryLayout<pid_t>.size ? address.data.bytes.load(fromByteOffset: 0, as: pid_t.self) : nil
        }
        let target = pid.flatMap(processName(of:))
        return target.map { name in "\(code) (\(name))" } ?? code
    }

    package static func send<Value: Sendable>(
        _ event: sending NSAppleEventDescriptor,
        within deadline: Duration?,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value,
    ) async throws(AppleEventFailure) -> Value {
        let eventCode = (UInt64(event.eventClass) << 32 | UInt64(event.eventID)).codeString
        let (replies, answer) = AsyncStream<Result<Value, AppleEventFailure>>.makeStream()
        Task(executorPreference: appleEventQueue) { [event] in
            let options: SendOptions = [.waitForReply, .neverInteract, SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))]
            let reply: NSAppleEventDescriptor?
            let thrown: OSStatus?
            do {
                reply = try event.sendEvent(options: options, timeout: deadline.map { deadline in (deadline / .seconds(1)).magnitude } ?? NSAppleEventTimeOutDefault)
                thrown = nil
            } catch {
                reply = nil
                thrown = OSStatus(truncatingIfNeeded: (error as NSError).code)
            }
            let status = thrown ?? reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr
            if status == noErr {
                answer.yield(.success(reading(reply?.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) ?? .null())))
            } else {
                let subject = event.failureSubject()
                let reason: AppleEventFailure.Reason
                if isUnconsented(status) {
                    let decided = await event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))?.consent(to: event.eventClass, event.eventID, asking: false) ?? status
                    let consent = AppleEventFailure.Status(decided == OSStatus(errAEEventWouldRequireUserConsent) ? decided : status)
                    reason = .unconsented(consent, settings: Permission.automationSettingsURI)
                } else if isUndelivered(status) {
                    reason = .undelivered(AppleEventFailure.Status(status))
                } else if thrown != nil, isUnanswered(status) {
                    reason = .unanswered(AppleEventFailure.Status(status))
                } else {
                    let message = (reply?.paramDescriptor(forKeyword: AEKeyword(keyErrorString)) ?? reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorBriefMessage)))?.stringValue
                    let offending = formatOffending.flatMap { format in reply?.paramDescriptor(forKeyword: AEKeyword(kOSAErrorOffendingObject)).flatMap(format) }
                    reason = .replied(AppleEventFailure.Status(status), message: message, offending: offending)
                }
                answer.yield(.failure(AppleEventFailure(subject: subject, reason: reason)))
            }
            answer.finish()
        }
        return try (await replies.first { _ in true } ?? .failure(AppleEventFailure(subject: eventCode, reason: .cancelled))).get()
    }

    @concurrent
    package func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
