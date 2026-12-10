import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedEncodable
@TaggedDecodable
public enum DisplaySelector: Hashable, Sendable {
    case next
    case previous
    case direction(direction: DisplayDirection)
    case index(slot: Int)
}

@TaggedEncodable
@TaggedDecodable
public enum SpaceSelector: Hashable, Sendable {
    case next
    case previous
    case index(slot: Int)
}

public enum SystemWindowCommand: String, Hashable, Codable, Sendable, CaseIterable {
    case fullscreen
    case hide
    case minimize
    case minimizeOthers
    case close
    case quit
}

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable
@TaggedDecodable
public indirect enum WindowCommand: Hashable, Sendable {
    // --- [CASES]

    case place(action: WindowAction)
    case custom(name: String, placement: CustomPlacement)
    case cycle(id: String, steps: [Self], reverseOnShift: Bool)
    case snapEdge(edge: LayoutEdge)
    case zone(index: Int)
    case zoneSpan(start: Int, end: Int)
    case tileFocus(direction: DisplayDirection)
    case tileSwap(direction: DisplayDirection)
    case tileMove(direction: DisplayDirection)
    case tilePromote
    case tileToggleFloat
    case tileBalance
    case tileFlatten
    case tileLayout(style: ContainerStyle)
    case stripMove(offset: Int)
    case stripResize(size: ProportionalSize)
    case stripCenter
    case stripToggleTabbed
    case stripConsume(direction: DisplayDirection)
    case stripExpel
    case switcherMove(direction: SwitcherNavigation)
    case switcherAction(action: SwitcherInlineAction)
    case display(selector: DisplaySelector)
    case space(selector: SpaceSelector)
    case system(command: SystemWindowCommand)
    case stash(edge: LayoutEdge)
    case unstash(edge: LayoutEdge)
    case undo
    case initial
    case paired(primary: Self, opposite: Self)

    // --- [CODEC]

    public func encodedJSON(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }
}

public struct BindingLink<Trigger: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let id: UUID
    public let trigger: Trigger
    public let command: WindowCommand
    public let sequenceOriginID: UUID?

    public init(trigger: Trigger, command: WindowCommand, id: UUID = UUID(), sequenceOriginID: UUID? = nil) {
        self.id = id
        self.trigger = trigger
        self.command = command
        self.sequenceOriginID = sequenceOriginID
    }
}

public struct BindingStore<Trigger: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let bindings: [BindingLink<Trigger>]

    public init(bindings: [BindingLink<Trigger>] = []) {
        self.bindings = bindings
    }

    public func adding(_ binding: BindingLink<Trigger>) -> Self {
        Self(bindings: bindings + [binding])
    }

    public func removing(id: UUID) -> Self {
        Self(bindings: bindings.filter { item in item.id != id })
    }

    public func link(for trigger: Trigger) -> BindingLink<Trigger>? {
        bindings.first { item in item.trigger == trigger }
    }

    public func command(for trigger: Trigger) -> WindowCommand? {
        link(for: trigger)?.command
    }

    public func encodedJSON(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }
}

public struct WindowRuleOutcome: Hashable, Codable, Sendable {
    public let displayIndex: Int?
    public let spaceIndex: Int?
    public let zoneIndex: Int?
    public let manageFloating: Bool?
    public let stickyAcrossSpaces: Bool?
    public let opacity: Double?
    public let scratchpadName: String?
    public let command: WindowCommand?
    public let isOneShot: Bool

    public init(
        displayIndex: Int? = nil,
        spaceIndex: Int? = nil,
        zoneIndex: Int? = nil,
        manageFloating: Bool? = nil,
        stickyAcrossSpaces: Bool? = nil,
        opacity: Double? = nil,
        scratchpadName: String? = nil,
        command: WindowCommand? = nil,
        isOneShot: Bool = false,
    ) {
        self.displayIndex = displayIndex
        self.spaceIndex = spaceIndex
        self.zoneIndex = zoneIndex
        self.manageFloating = manageFloating
        self.stickyAcrossSpaces = stickyAcrossSpaces
        self.opacity = opacity
        self.scratchpadName = scratchpadName
        self.command = command
        self.isOneShot = isOneShot
    }
}

public struct WindowRule: Hashable, Codable, Sendable {
    public let id: UUID
    public let appBundlePattern: String?
    public let titlePattern: String?
    public let rolePattern: String?
    public let subrolePattern: String?
    public let outcome: WindowRuleOutcome

    public init(
        outcome: WindowRuleOutcome,
        id: UUID = UUID(),
        appBundlePattern: String? = nil,
        titlePattern: String? = nil,
        rolePattern: String? = nil,
        subrolePattern: String? = nil,
    ) {
        self.id = id
        self.appBundlePattern = appBundlePattern
        self.titlePattern = titlePattern
        self.rolePattern = rolePattern
        self.subrolePattern = subrolePattern
        self.outcome = outcome
    }
}

public struct RuleTarget: Hashable, Codable, Sendable {
    public let appBundleID: String
    public let title: String
    public let role: String?
    public let subrole: String?

    public init(appBundleID: String, title: String, role: String? = nil, subrole: String? = nil) {
        self.appBundleID = appBundleID
        self.title = title
        self.role = role
        self.subrole = subrole
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct RuleMatcher: Hashable, Codable, Sendable {
    public let rules: [WindowRule]
    public let excludedApps: Set<String>

    public init(rules: [WindowRule] = [], excludedApps: Set<String> = []) {
        self.rules = rules
        self.excludedApps = excludedApps
    }

    public func isExcluded(_ bundleID: String) -> Bool {
        excludedApps.contains(bundleID)
    }

    public func matchingOutcomes(for target: RuleTarget) -> [WindowRuleOutcome] {
        guard !isExcluded(target.appBundleID) else { return [] }
        return rules.compactMap { rule in matches(rule, target: target) ? rule.outcome : nil }
    }

    public func matches(_ rule: WindowRule, target: RuleTarget) -> Bool {
        matchesPattern(rule.appBundlePattern, against: target.appBundleID)
            && matchesPattern(rule.titlePattern, against: target.title)
            && matchesPattern(rule.rolePattern, against: target.role)
            && matchesPattern(rule.subrolePattern, against: target.subrole)
    }

    private func matchesPattern(_ pattern: String?, against value: String?) -> Bool {
        guard let pattern else { return true }
        guard let value, let regex = try? Regex(pattern) else { return false }
        return value.firstMatch(of: regex) != nil
    }
}
