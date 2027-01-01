public import Containers
public import Encoding
public import Foundation
internal import MemberwiseInit
internal import Search
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RuleTarget: Hashable, Codable, Sendable {
    public let appBundleID: String
    public let title: String
    public var role: String?
    public var subrole: String?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        UTF8Key(lhs.appBundleID) == UTF8Key(rhs.appBundleID) && UTF8Key(lhs.title) == UTF8Key(rhs.title) && lhs.role.map(UTF8Key.init) == rhs.role.map(UTF8Key.init)
            && lhs.subrole.map(UTF8Key.init) == rhs.subrole.map(UTF8Key.init)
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

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct WindowRuleOutcome: Hashable, Codable, Sendable {
    public var displayIndex: Int?
    public var workspaceSlot: Tagged<VirtualWorkspace, Int>?
    public var zoneIndex: Int?
    public var manageFloating: Bool?
    public var stickyAcrossSpaces: Bool?
    public var opacity: Double?
    public var scratchpadName: String?
    public var command: WindowCommand?
    public var isOneShot: Bool = false
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct WindowRule: Editable, Identifiable, Hashable, Codable, Sendable {
    public var outcome: WindowRuleOutcome
    public var id: UUID = UUID()
    public var appBundlePattern: RulePattern?
    public var titlePattern: RulePattern?
    public var rolePattern: RulePattern?
    public var subrolePattern: RulePattern?

    public func matches(_ target: RuleTarget, since previous: RuleTarget? = nil, within limit: Duration? = nil) -> Bool {
        let timeout = limit ?? .milliseconds(50)
        func results(for target: RuleTarget) -> some Sequence<Bool?> {
            let constraints: [(pattern: RulePattern?, text: String?)] = [
                (appBundlePattern, target.appBundleID), (titlePattern, target.title), (rolePattern, target.role), (subrolePattern, target.subrole)
            ]
            return constraints.lazy.map { pattern, text in pattern.map { $0.matches(text, within: timeout) } ?? true }
        }
        return results(for: target).allSatisfy { $0 == true } && (previous.map { results(for: $0).contains(false) } ?? true)
    }
}

@MemberwiseInit(.public) public struct RuleMatcher: Hashable, Codable, Sendable {
    public var rules: [WindowRule] = []
    public var excludedApps: Set<String> = []
    @Init @Seconds public var patternTimeout: Duration? = nil

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(rules, forKey: .rules)
        try fields.encode(excludedApps, forKey: .excludedApps)
        try fields.encodeIfPresent(patternTimeout?.secondCount, forKey: .patternTimeout)
    }

    public func matching(_ target: RuleTarget, since previous: RuleTarget? = nil, within limit: Duration? = nil) -> [WindowRule] {
        excludedApps.contains(target.appBundleID) || previous == target ? [] : rules.filter { $0.matches(target, since: previous, within: limit ?? patternTimeout) }
    }
}
