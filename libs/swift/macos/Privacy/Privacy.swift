@unsafe @preconcurrency import ApplicationServices
package import CasePaths
import Configuration
import CoreGraphics
import Darwin
package import Encoding
import Foundation
package import Processes
import System
package import Telemetry

// --- [CONSTANTS] -----------------------------------------------------------------------

private let privacySettingsBase = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?"

// --- [MODELS] --------------------------------------------------------------------------

package enum Permission: String, CaseIterable, Sendable {
    case accessibility
    case screenCapture
    case postEvent

    package static let automationSettingsURI: String = privacySettingsBase + "Privacy_Automation"

    private var settingsURI: String {
        switch self {
            case .accessibility, .postEvent: privacySettingsBase + "Privacy_Accessibility"
            case .screenCapture: privacySettingsBase + "Privacy_ScreenCapture"
        }
    }

    private func isHeld(asking: Bool) -> Bool {
        switch (self, asking) {
            case (.accessibility, _): unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): asking] as CFDictionary)
            case (.screenCapture, false): CGPreflightScreenCaptureAccess()
            case (.screenCapture, true): CGRequestScreenCaptureAccess()
            case (.postEvent, false): CGPreflightPostEventAccess()
            case (.postEvent, true): CGRequestPostEventAccess()
        }
    }

    package var missing: PrivacyFailure? {
        guard !isHeld(asking: false) else { return nil }
        let process: pid_t = getpid()
        let parent: String? = Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: process) })[case: \.success].flatMap { (responsible: pid_t) -> String? in
            responsible == process ? nil : ProcessInstance.name(of: responsible)
        }
        return PrivacyFailure(subject: rawValue, reason: .denied(responsible: parent, settings: settingsURI))
    }

    package func check() throws(PrivacyFailure) {
        if let missing { throw missing }
    }

    package static func requestMissing(for identity: ProgramIdentity) throws(AggregateError<PrivacyFailure>) {
        let missing = allCases.filter { permission in !permission.isHeld(asking: false) }
        guard !missing.isEmpty else { return }
        let process: pid_t = getpid()
        let designated: Result<Data, PrivacyFailure>? =
            switch Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: process) }) {
                case .success(process):
                    Result { () throws(ProcessFailure) -> Data in try ProcessInstance.current().designatedRequirement() }
                        .mapError { (error: ProcessFailure) -> PrivacyFailure in PrivacyFailure(subject: identity.identifier, reason: .process(error)) }
                case .success: nil
                case .failure(let error): .failure(PrivacyFailure(subject: identity.identifier, reason: .process(ProcessFailure(subject: String(process), reason: .system(error)))))
            }
        for permission in missing {
            let key: ConfigKey = ["grants", "requested", permission.rawValue]
            guard case .success(let requirement) = designated, identity.settings.bytes(forKey: key).map(Data.init) != requirement else { continue }
            _ = permission.isHeld(asking: true)
            identity.store(requirement, forKey: key)
        }
        let failures: [PrivacyFailure] = [designated?[case: \.failure]].compactMap(\.self) + missing.compactMap(\.missing)
        if let aggregated = AggregateError(failures) { throw aggregated }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case denied(responsible: String?, settings: String)
        case process(ProcessFailure)
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .denied: [:]
            case .process(let failure): [NSUnderlyingErrorKey: failure]
        }
    }
}
