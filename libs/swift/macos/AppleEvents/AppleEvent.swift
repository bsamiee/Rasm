import Carbon.OpenScripting
package import CasePaths
import CoreServices
package import Encoding
package import Foundation
import Processes

// --- [ERRORS] --------------------------------------------------------------------------

package struct AppleEventFailure: ModuleError, Equatable {
    package struct Status: Equatable, Sendable, StatusCode {
        package let code: OSStatus

        package init(_ code: OSStatus) { self.code = code }

        package var name: String { Self.constant(of: code) }
    }

    @CasePathable
    package enum Reason: Equatable, Sendable {
        case undeclared
        case osa(Status)
        case foundation(NSError)
        case unmatched(Unmatched)
        case unencodable
        case activating
        case unconsented(Status, settings: URL)
        case undelivered(Status)
        case unanswered(Status)
        case replied(Status, message: String?, offending: String?)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .foundation(let error): [NSUnderlyingErrorKey: error]
            case .unmatched(let miss): [NSUnderlyingErrorKey: miss]
            case .osa(let status), .unconsented(let status, _), .undelivered(let status), .unanswered(let status), .replied(let status, _, _):
                [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(status.code))]
            case .undeclared, .unencodable, .activating, .cancelled: [:]
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

let appleEventQueue = DispatchQueue(label: "AppleEvents", attributes: .concurrent)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAppleEventDescriptor {
    package static let replyDeadline: Duration = .seconds(120)

    private static let automationSettings: URL = {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") else {
            preconditionFailure("Automation settings URL is malformed")
        }
        return settings
    }()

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
                    .unconsented(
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
        within deadline: Duration?,
        formatOffending: (@Sendable (NSAppleEventDescriptor) -> String?)? = nil,
        reading: @escaping @Sendable (NSAppleEventDescriptor) -> Value,
    ) async throws(AppleEventFailure) -> Value {
        let subject = event.failureSubject()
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
                answer.yield(.failure(event.classifyFailure(subject: subject, status: status, thrown: thrown != nil, reply: reply, formatOffending: formatOffending)))
            }
            answer.finish()
        }
        return try (await replies.first { _ in true } ?? .failure(AppleEventFailure(subject: subject, reason: .cancelled))).get()
    }

    @concurrent
    package func consent(to eventClass: AEEventClass, _ eventID: AEEventID, asking: Bool) async -> OSStatus {
        await withTaskExecutorPreference(appleEventQueue) { unsafe AEDeterminePermissionToAutomateTarget(aeDesc, eventClass, eventID, asking) }
    }
}
