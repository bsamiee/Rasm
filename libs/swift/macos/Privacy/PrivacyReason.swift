public import CasePaths
public import Errors
public import Foundation
public import Host
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
public enum PrivacyReason {
    case denied(responsible: String?, settings: URL)
    case unknown(responsible: String?, settings: URL)
    case restricted(settings: URL)
    case notificationUnavailable
    case system(Errno)
    case notify(NotifyStatus)

    public func recoverySuggestion(for subject: String) -> String? {
        switch self {
            case .denied(let responsible, let settings), .unknown(let responsible, let settings):
                "Enable \(subject) permission for \(responsible ?? "this app") in System Settings (\(settings.absoluteString))."
            case .restricted(let settings):
                "\(subject) permission is restricted by policy; inspect System Settings (\(settings.absoluteString))."
            case .notificationUnavailable, .system, .notify:
                nil
        }
    }
}
