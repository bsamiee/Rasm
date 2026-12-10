internal import CoreGraphics
internal import Encoding
public import Foundation
internal import Synchronization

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

    // --- [QUERIES]

    public var requiresTargetWindow: Bool { requiresTargetWindow(shiftHeld: false) }

    public func requiresTargetWindow(shiftHeld: Bool) -> Bool {
        sequence(state: (command: Optional(self), shiftHeld: shiftHeld)) { pending -> Bool? in
            guard let command = pending.command else { return nil }
            pending.command = nil
            switch command {
                case .paired(let primary, let opposite):
                    pending = (pending.shiftHeld ? opposite : primary, false)
                    return false
                case .space, .unstash, .switcherMove, .switcherAction, .tileBalance, .tileFlatten, .tileLayout,
                    .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel:
                    return false
                case .place, .custom, .cycle, .snapEdge, .zone, .zoneSpan, .tileFocus, .tileSwap, .tileMove,
                    .tilePromote, .tileToggleFloat, .display, .system, .stash, .undo, .initial:
                    return true
            }
        }.contains(true)
    }

    public var opposite: Self? {
        switch self {
            case .place(let action): action.opposite.map { .place(action: $0) }
            case .custom(let name, let placement): placement.opposite.map { .custom(name: name, placement: $0) }
            case .paired(_, let opposite): opposite
            case .snapEdge(let edge): .snapEdge(edge: edge.opposite)
            case .tileFocus(let direction): .tileFocus(direction: direction.opposite)
            case .tileSwap(let direction): .tileSwap(direction: direction.opposite)
            case .tileMove(let direction): .tileMove(direction: direction.opposite)
            case .stripConsume(let direction): .stripConsume(direction: direction.opposite)
            case .stripMove(let offset) where offset != Int.min: .stripMove(offset: -offset)
            case .switcherMove(let direction): .switcherMove(direction: direction.opposite)
            case .display(.next): .display(selector: .previous)
            case .display(.previous): .display(selector: .next)
            case .display(.direction(let direction)): .display(selector: .direction(direction: direction.opposite))
            case .space(.next): .space(selector: .previous)
            case .space(.previous): .space(selector: .next)
            case .stash(let edge): .unstash(edge: edge)
            case .unstash(let edge): .stash(edge: edge)
            case .tileToggleFloat, .stripToggleTabbed: self
            case .cycle, .zone, .zoneSpan, .tilePromote, .tileBalance, .tileFlatten, .tileLayout,
                .stripMove, .stripResize, .stripCenter, .stripExpel, .switcherAction, .display(.index),
                .space(.index), .system, .undo, .initial:
                nil
        }
    }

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

extension WindowAction {
    fileprivate var opposite: Self? {
        switch self {
            case .region(let rect): .region(rect: Self.reflectedRegion(rect))
            case .snapRegion(let rect): .snapRegion(rect: Self.reflectedRegion(rect))
            case .move(let delta): .move(delta: CGVector(dx: -delta.dx, dy: -delta.dy))
            case .resize(let edges, let delta, let threshold):
                .resize(edges: edges, delta: CGVector(dx: -delta.dx, dy: -delta.dy), pinThreshold: threshold)
            case .adjustSize(let axis, let delta, let threshold):
                .adjustSize(axis: axis, delta: -delta, pinThreshold: threshold)
            case .scaleUniform(let factor, let minWidth, let minHeight) where factor > 0:
                .scaleUniform(factor: 1 / factor, minWidth: minWidth, minHeight: minHeight)
            case .doubleAxis(let axis): .halveAxis(axis: axis)
            case .halveAxis(let axis): .doubleAxis(axis: axis)
            case .proportional(let source, let target): .proportional(from: target, to: source)
            case .sized(let width, let height, let anchor):
                anchor.opposite.map { .sized(width: width, height: height, anchor: $0) }
            case .custom(let placement): placement.opposite.map { .custom(placement: $0) }
            case .aligned, .center, .reasonableSize, .maximizeAxis, .scaleUniform, .fill:
                nil
        }
    }

    private static func reflectedRegion(_ region: CGRect) -> CGRect {
        let reflected = CGRect(x: 1 - region.maxX, y: 1 - region.maxY, width: region.width, height: region.height)
        let presetRegions = WindowPlacement.PlacementPreset.allCases.compactMap { preset -> CGRect? in
            switch preset.command {
                case .place(.region(let bounds)): bounds
                default: nil
            }
        }
        guard presetRegions.contains(region) else { return reflected }
        let tolerance = 2 * CGFloat.ulpOfOne
        return presetRegions.first { candidate in
            abs(candidate.minX - reflected.minX) <= tolerance
                && abs(candidate.minY - reflected.minY) <= tolerance
                && candidate.size == reflected.size
        } ?? reflected
    }
}

extension CustomPlacement {
    fileprivate var opposite: Self? {
        switch positionMode {
            case .anchor(let anchor):
                anchor.opposite.map { Self(unit: unit, sizeMode: sizeMode, positionMode: .anchor(anchor: $0)) }
            case .coordinates: nil
        }
    }
}

extension CustomAnchor {
    fileprivate var opposite: Self? {
        switch self {
            case .topLeading: .bottomTrailing
            case .top: .bottom
            case .topTrailing: .bottomLeading
            case .leading: .trailing
            case .trailing: .leading
            case .bottomLeading: .topTrailing
            case .bottom: .top
            case .bottomTrailing: .topLeading
            case .center, .macOSCenter: nil
        }
    }
}

extension SwitcherNavigation {
    fileprivate var opposite: Self {
        switch self {
            case .next: .previous
            case .previous: .next
            case .up: .down
            case .down: .up
            case .left: .right
            case .right: .left
            case .first: .last
            case .last: .first
        }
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
    // --- [PROPERTIES]

    public let id: UUID
    public let outcome: WindowRuleOutcome
    private let appBundleExpression: CompiledRulePattern?
    private let titleExpression: CompiledRulePattern?
    private let roleExpression: CompiledRulePattern?
    private let subroleExpression: CompiledRulePattern?

    // --- [QUERIES]

    public var appBundlePattern: String? { appBundleExpression?.source }
    public var titlePattern: String? { titleExpression?.source }
    public var rolePattern: String? { roleExpression?.source }
    public var subrolePattern: String? { subroleExpression?.source }
    public var hasValidPatterns: Bool {
        [appBundleExpression, titleExpression, roleExpression, subroleExpression].allSatisfy { $0?.isValid ?? true }
    }

    // --- [INITIALIZATION]

    public init(
        outcome: WindowRuleOutcome,
        id: UUID = UUID(),
        appBundlePattern: String? = nil,
        titlePattern: String? = nil,
        rolePattern: String? = nil,
        subrolePattern: String? = nil,
    ) {
        self.id = id
        self.outcome = outcome
        appBundleExpression = appBundlePattern.map(CompiledRulePattern.init)
        titleExpression = titlePattern.map(CompiledRulePattern.init)
        roleExpression = rolePattern.map(CompiledRulePattern.init)
        subroleExpression = subrolePattern.map(CompiledRulePattern.init)
    }

    // --- [MATCHING]

    fileprivate func matches(_ target: RuleTarget) -> Bool {
        (appBundleExpression?.matches(target.appBundleID) ?? true)
            && (titleExpression?.matches(target.title) ?? true)
            && (roleExpression?.matches(target.role) ?? true)
            && (subroleExpression?.matches(target.subrole) ?? true)
    }

    // --- [CODING]

    private enum CodingKeys: String, CodingKey {
        case id, outcome
        case appBundleExpression = "appBundlePattern"
        case titleExpression = "titlePattern"
        case roleExpression = "rolePattern"
        case subroleExpression = "subrolePattern"
    }
}

private final class CompiledRulePattern: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    let source: String
    private let expression: Mutex<Regex<AnyRegexOutput>?>

    var isValid: Bool { expression.withLock { $0 != nil } }

    // --- [INITIALIZATION]

    init(_ source: String) {
        self.source = source
        expression = Mutex(try? Regex<AnyRegexOutput>(source))
    }

    // --- [MATCHING]

    func matches(_ target: String?) -> Bool {
        guard let target else { return false }
        return expression.withLock { regex in
            regex.map { target.firstMatch(of: $0) != nil } ?? false
        }
    }

    // --- [CODING]

    convenience init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(source)
    }

    // --- [IDENTITY]

    static func == (lhs: CompiledRulePattern, rhs: CompiledRulePattern) -> Bool { lhs.source == rhs.source }

    func hash(into hasher: inout Hasher) { hasher.combine(source) }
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
        rule.matches(target)
    }
}
