internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Search
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RuleTarget: Hashable, Codable, Sendable {
    public let appBundleID: String
    public let title: String
    public var role: String? = nil
    public var subrole: String? = nil

    public static func == (lhs: Self, rhs: Self) -> Bool {
        UTF8Key(lhs.appBundleID) == UTF8Key(rhs.appBundleID) && UTF8Key(lhs.title) == UTF8Key(rhs.title)
            && lhs.role.map(UTF8Key.init) == rhs.role.map(UTF8Key.init) && lhs.subrole.map(UTF8Key.init) == rhs.subrole.map(UTF8Key.init)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(UTF8Key(appBundleID))
        hasher.combine(UTF8Key(title))
        hasher.combine(role.map(UTF8Key.init))
        hasher.combine(subrole.map(UTF8Key.init))
    }
}

public final class RulePattern: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    private let expression: NSRegularExpression

    public init?(rawValue: String) {
        do { expression = try NSRegularExpression(pattern: rawValue, options: .useUnicodeWordBoundaries) } catch { return nil }
        self.rawValue = rawValue
    }

    public static func == (lhs: RulePattern, rhs: RulePattern) -> Bool { UTF8Key(lhs.rawValue) == UTF8Key(rhs.rawValue) }

    public static func != (lhs: RulePattern, rhs: RulePattern) -> Bool { !(lhs == rhs) }

    public func hash(into hasher: inout Hasher) { hasher.combine(UTF8Key(rawValue)) }

    fileprivate func matches(_ text: String?, within limit: Duration) -> Bool? {
        let clock = ContinuousClock()
        return switch text {
        case let text?: expression.containsMatch(in: text, range: NSRange(text.startIndex..., in: text), until: clock.now.advanced(by: limit), clock: clock)
        case nil: false
        }
    }
}

@MemberwiseInit(.public) public struct WindowRuleOutcome: Hashable, Codable, Sendable {
    public var displayIndex: Int? = nil
    public var workspaceSlot: Tagged<VirtualWorkspace, Int>? = nil
    public var zoneIndex: Int? = nil
    public var manageFloating: Bool? = nil
    public var stickyAcrossSpaces: Bool? = nil
    public var opacity: Double? = nil
    public var scratchpadName: String? = nil
    public var command: WindowCommand? = nil
    public var isOneShot: Bool = false
}

@MemberwiseInit(.public) public struct WindowRule: Identifiable, Hashable, Codable, Sendable {
    public let outcome: WindowRuleOutcome
    public var id: UUID = UUID()
    public var appBundlePattern: RulePattern? = nil
    public var titlePattern: RulePattern? = nil
    public var rolePattern: RulePattern? = nil
    public var subrolePattern: RulePattern? = nil

    public func matches(_ target: RuleTarget, within limit: Duration = .milliseconds(50)) -> Bool { evaluate(target, within: limit) == true }

    func evaluate(_ target: RuleTarget, within limit: Duration) -> Bool? {
        let constraints: [(pattern: RulePattern?, text: String?)] = [(appBundlePattern, target.appBundleID), (titlePattern, target.title), (rolePattern, target.role), (subrolePattern, target.subrole)]
        return constraints.reduce(Optional(true)) { result, constraint in
            let isMet = result == false ? result : constraint.pattern.map { pattern in pattern.matches(constraint.text, within: limit) } ?? result
            return isMet == true ? result : isMet
        }
    }
}

@MemberwiseInit(.public) public struct RuleMatcher: Hashable, Codable, Sendable {
    public var rules: [WindowRule] = []
    public var excludedApps: Set<String> = []

    public func matching(_ target: RuleTarget, since previous: RuleTarget? = nil, within limit: Duration = .milliseconds(50)) -> [WindowRule] {
        excludedApps.contains(target.appBundleID) || previous == target
            ? []
            : rules.filter { rule in
                rule.evaluate(target, within: limit) == true && (previous.map { former in rule.evaluate(former, within: limit) == false } ?? true)
            }
    }
}
