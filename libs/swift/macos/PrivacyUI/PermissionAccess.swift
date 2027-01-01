public import Foundation
public import Privacy

// --- [TYPES] ---------------------------------------------------------------------------

public struct PermissionAccess: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case allow
        case settings

        func titles(settings: LocalizedStringResource?) -> (idle: LocalizedStringResource, running: LocalizedStringResource) {
            switch self {
            case .allow: (.allow, .requesting)
            case .settings: (settings ?? .openSystemSettings, .opening)
            }
        }
    }

    enum Attempt: Equatable, Sendable {
        case submitted(Action)
        case refreshing(Permission, PrivacyError)
        case unanswered(PrivacyError)
        case unopened
        case requested
    }

    public private(set) var reading: Permission.Status?
    private var decision: Permission.Status?
    private var rejection: ObjectIdentifier?
    var attempt: Attempt?

    public init(_ reading: Permission.Status? = nil) {
        self.reading = reading
        decision = reading == .unavailable ? nil : reading
    }

    public var title: LocalizedStringResource {
        switch reading {
        case nil: .checkingAccess
        case .granted?: .allowed
        case .denied?: .denied
        case .notDetermined?: .undecided
        case .restricted?: .restricted
        case .unavailable?: .accessUnavailable
        }
    }

    public func action(isRequestable: Bool = true) -> Action? {
        switch (reading, attempt) {
        case (nil, _), (.granted?, _), (.restricted?, _), (.unavailable?, _): nil
        case (.denied?, .submitted(let action)?), (.notDetermined?, .submitted(let action)?): action
        case (.notDetermined?, nil) where isRequestable: .allow
        case (.denied?, _), (.notDetermined?, _): .settings
        }
    }

    // --- [REQUESTS]

    var resettingRequest: Self {
        var reset = self
        reset.attempt = nil
        reset.rejection = nil
        return reset
    }

    func action(for permission: Permission) -> Action? { action(isRequestable: permission.isRequestable) }

    mutating func observe(_ status: Permission.Status) {
        attempt =
            switch (attempt, status) {
            case (_, .unavailable): attempt
            case (.submitted(.allow)?, .denied) where decision == .notDetermined: attempt
            case (.refreshing(let permission, let error)?, .denied): if case .denied(permission, _) = error { .unanswered(error) } else { nil }
            case (.refreshing(let permission, let error)?, .notDetermined) where decision == .notDetermined: if case .notDetermined(permission, _) = error { .unanswered(error) } else { .requested }
            default: status == decision ? attempt : nil
            }
        reading = status
        decision = status == .unavailable ? decision : status
        rejection = attempt == .unopened ? rejection : nil
    }

    mutating func conclude(with outcome: Attempt?, progress: ObjectIdentifier? = nil) {
        (attempt, rejection) =
            switch attempt {
            case .submitted?: (outcome ?? (decision == .notDetermined ? .requested : nil), outcome == .unopened ? progress : nil)
            default: (attempt, rejection)
            }
    }

    // --- [FEEDBACK]

    func guidance(for subject: @autoclosure () -> String, in locale: Locale = .current) -> String? {
        switch (attempt, reading) {
        case (.unanswered(let error)?, .denied?), (.unanswered(let error)?, .notDetermined?): error.recoverySuggestion(in: locale)
        case (.unopened?, .denied?), (.unopened?, .notDetermined?):
            String(localized: .init("Couldn’t open System Settings. In Privacy & Security, turn on \(subject()).", locale: locale, bundle: .module))
        default: nil
        }
    }

    func announcement(about subject: @autoclosure () -> String, since previous: Self?, in locale: Locale = .current) -> String? {
        switch (reading, previous?.decision) {
        case (.granted?, .denied?), (.granted?, .notDetermined?), (.granted?, .restricted?): String(localized: .init("\(subject()) allowed", locale: locale, bundle: .module))
        case (.denied?, .some), (.notDetermined?, .some):
            attempt == .unopened && (previous?.attempt != .unopened || previous?.rejection != rejection)
                ? String(localized: .init("Couldn’t open System Settings for \(subject()).", locale: locale, bundle: .module)) : nil
        default: nil
        }
    }
}
