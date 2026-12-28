internal import AccessibilityControl
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

enum AccessibilitySwitch: Sendable {
    enum Kind: CaseIterable, Sendable {
        case manualAccessibility
        case enhancedUserInterface

        var key: Attribute<Bool, ReadWrite<Bool>> {
            switch self {
            case .manualAccessibility: Element.Names().manualAccessibility
            case .enhancedUserInterface: Element.Names().enhancedUserInterface
            }
        }
    }

    case available
    case refused
    case alreadyEnabled
    case enabled
    case unconfirmed

    init() { self = .available }

    var isSettled: Bool { isServed || self == .refused }
    var isOwed: Bool { self == .enabled || self == .unconfirmed }
    var isServed: Bool { self == .enabled || self == .alreadyEnabled }

    mutating func launched() {
        self =
            switch self {
            case .refused: .available
            default: self
            }
    }

    mutating func wrote(_ enabled: Bool, acknowledged: Result<Bool, AutomationError>, launched: Bool) {
        self =
            switch (self, enabled, acknowledged) {
            case (_, false, .success), (_, _, .failure(.system(.noSuchProcess))): .available
            case (.available, true, .success(true)): .enabled
            case (.available, true, .failure(.unansweredMayHaveRun)): .unconfirmed
            case (.available, true, .failure(let failure)) where failure.isUnanswered || failure == .cancelled: .available
            case (.available, true, _) where launched: .refused
            default: self
            }
    }

    mutating func read(served: Bool) -> Bool {
        let changed = served != isServed
        self =
            switch (self, served) {
            case (.enabled, true), (.unconfirmed, true): .enabled
            case (_, true): .alreadyEnabled
            case (.refused, false): .refused
            case (_, false): .available
            }
        return changed
    }
}
