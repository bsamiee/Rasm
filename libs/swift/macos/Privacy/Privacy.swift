@unsafe @preconcurrency import ApplicationServices
package import CasePaths
import CoreGraphics
import Darwin
import Dispatch
package import Encoding
import Foundation
package import IOKit.hidsystem
import Processes
import SPI.TCC
package import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let privacySettingsBase = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?"

// --- [MODELS] --------------------------------------------------------------------------

package enum Permission: CaseIterable, Sendable {
    // --- [ACCESS]

    case accessibility
    case screenCapture
    case postEvent
    case listenEvent

    package static let automationSettingsURI: String = privacySettingsBase + "Privacy_Automation"

    private var host: (access: () -> IOHIDAccessType, request: () -> Bool, anchor: String) {
        switch self {
            case .accessibility:
                (
                    { () -> IOHIDAccessType in TCCAccessPreflight(kTCCServiceAccessibility, nil) },
                    { () -> Bool in unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) },
                    "Privacy_Accessibility",
                )
            case .screenCapture: ({ () -> IOHIDAccessType in TCCAccessPreflight(kTCCServiceScreenCapture, nil) }, CGRequestScreenCaptureAccess, "Privacy_ScreenCapture")
            case .postEvent: ({ () -> IOHIDAccessType in IOHIDCheckAccess(kIOHIDRequestTypePostEvent) }, { () -> Bool in IOHIDRequestAccess(kIOHIDRequestTypePostEvent) }, "Privacy_Accessibility")
            case .listenEvent: ({ () -> IOHIDAccessType in IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) }, { () -> Bool in IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }, "Privacy_ListenEvent")
        }
    }

    package var access: IOHIDAccessType { host.access() }

    package var missing: PrivacyFailure? {
        let state: IOHIDAccessType = access
        guard state != kIOHIDAccessTypeGranted else { return nil }
        let process: pid_t = getpid()
        let parent: String? = Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: process) })[case: \.success].flatMap { (responsible: pid_t) -> String? in
            responsible == process ? nil : ProcessInstance.name(of: responsible)
        }
        let settings: String = privacySettingsBase + host.anchor
        let reason: PrivacyFailure.Reason =
            switch state {
                case kIOHIDAccessTypeDenied: .denied(responsible: parent, settings: settings)
                default: .unknown(responsible: parent, settings: settings)
            }
        return PrivacyFailure(subject: String(describing: self), reason: reason)
    }

    package func check() throws(PrivacyFailure) {
        if let missing { throw missing }
    }

    // --- [REQUESTS]

    private static let requests = DispatchSerialQueue(label: String(reflecting: Self.self))

    @concurrent
    package static func request(_ permissions: [Self]) async throws(AggregateError<PrivacyFailure>) {
        let failures: [PrivacyFailure] = await withTaskExecutorPreference(requests) { () -> [PrivacyFailure] in
            let process: pid_t = getpid()
            let responsible: Result<pid_t, Errno> = Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: process) })
            for permission in permissions where responsible == .success(process) && permission.access == kIOHIDAccessTypeUnknown {
                _ = permission.host.request()
            }
            let unread: PrivacyFailure? = responsible[case: \.failure].map { (error: Errno) -> PrivacyFailure in PrivacyFailure(subject: String(process), reason: .system(error)) }
            return [unread].compactMap(\.self) + permissions.compactMap(\.missing)
        }
        if let aggregated = AggregateError(failures) { throw aggregated }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case denied(responsible: String?, settings: String)
        case unknown(responsible: String?, settings: String)
        case system(Errno)
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .denied, .unknown: [:]
            case .system(let error): [NSUnderlyingErrorKey: error]
        }
    }
}
