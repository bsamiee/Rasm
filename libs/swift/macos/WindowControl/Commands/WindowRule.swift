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
    private let source: UTF8Key
    private let expression: NSRegularExpression

    public var rawValue: String { source.text }

    public init?(rawValue: String) {
        source = UTF8Key(rawValue)
        do { expression = try NSRegularExpression(pattern: source.text, options: .useUnicodeWordBoundaries) } catch { return nil }
    }

    public static func == (lhs: RulePattern, rhs: RulePattern) -> Bool { lhs.source == rhs.source }
    public static func != (lhs: RulePattern, rhs: RulePattern) -> Bool { lhs.source != rhs.source }

    public func hash(into hasher: inout Hasher) { hasher.combine(source) }

    fileprivate func matches(_ text: String?, within limit: Duration) -> Bool? { text.map { expression.containsMatch(in: $0, within: limit) } ?? false }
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
        let fields: [4 of (pattern: RulePattern?, current: String?, prior: String?)] = [
            (appBundlePattern, target.appBundleID, previous?.appBundleID), (titlePattern, target.title, previous?.title), (rolePattern, target.role, previous?.role),
            (subrolePattern, target.subrole, previous?.subrole)
        ]
        return fields.indices.allSatisfy { index in fields[index].pattern.map { $0.matches(fields[index].current, within: timeout) == true } ?? true }
            && (previous == nil
                || fields.indices.contains { index in
                    let (pattern, current, prior) = fields[index]
                    return pattern != nil && current.map(UTF8Key.init) != prior.map(UTF8Key.init) && pattern?.matches(prior, within: timeout) == false
                })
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
