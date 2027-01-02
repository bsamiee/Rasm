internal import Algorithms
public import CasePaths
public import CoreGraphics
internal import CoreHID
internal import Encoding
public import Foundation
public import HIDDevices
public import Host
public import Keyboard
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowRegion: String, CaseIterable, Codable, Sendable {
    case titleBar
    case dock
    case menuBar
    case notch
    case content
}

@DefaultedCodable @MemberwiseInit(.public, optionalsDefaultNil: true) public struct RuleContext: Hashable, Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Application: Codable, Hashable, Sendable {
        public var identifier: String?
        public var executable: String?
    }

    public struct Device: Codable, Hashable, Sendable {
        private enum CodingKeys: CodingKey { case interfaces, isBuiltInKeyboard }

        public let interfaces: Set<HIDConnection.Descriptor.Identity>
        public let isBuiltInKeyboard: Bool
        public let traits: Set<DevicePattern.Trait>

        public init(interfaces: Set<HIDConnection.Descriptor.Identity> = [], isBuiltInKeyboard: Bool = false) {
            (self.interfaces, self.isBuiltInKeyboard) = (interfaces, isBuiltInKeyboard)
            traits = DevicePattern.Trait.stated(by: interfaces, isBuiltInKeyboard: isBuiltInKeyboard)
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(interfaces: fields.decode(forKey: .interfaces, default: []), isBuiltInKeyboard: fields.decode(forKey: .isBuiltInKeyboard, default: false))
        }
    }

    @DefaultedCodable @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Element: Hashable, Sendable {
        public var role: String?
        public var subrole: String?
        public var title: String?
        public var windowFrame: CGRect?
    }

    @DefaultedCodable @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Preferences: Hashable, Sendable {
        public var scrollsNaturally = true
        public var usesStandardFunctionKeys = false
        public var language: String?
    }

    public var application: String?
    public var applications: [Application] = []
    public var device: UUID?
    public var devices: [UUID: Device] = [:]
    public var profile: UUID?
    public var source: KeyboardLayout.InputSource?
    public var window: String?
    public var element: Element = .init()
    public var preferences: Preferences = .init()
    public var present: Set<UUID> = []
    public var hour: Int?
    public var variables: [String: VariableValue] = [:]
    public var milliseconds: Int64 = 0
    public var region: WindowRegion?
    public var fingers = 0
    public var contacts: ContactCounts = .init()
    public var display: UInt32?
    public var buttons: Set<MouseButton> = []
    public var keyboardType: KeyboardReport.StandardType?
    public var isChanged = false
}

extension RuleContext {
    public enum Fact: String, CaseIterable, Sendable {
        case role = "accessibility.focused_ui_element.role_string"
        case subrole = "accessibility.focused_ui_element.subrole_string"
        case title = "accessibility.focused_ui_element.title_string"
        case windowTitle = "accessibility.focused_ui_element.window_title_string"
        case windowX = "accessibility.focused_ui_element.window_position_x"
        case windowY = "accessibility.focused_ui_element.window_position_y"
        case windowWidth = "accessibility.focused_ui_element.window_size_width"
        case windowHeight = "accessibility.focused_ui_element.window_size_height"
        case scrollsNaturally = "system.scroll_direction_is_natural"
        case usesStandardFunctionKeys = "system.use_fkeys_as_standard_function_keys"
        case language = "system.ui_language"
        case milliseconds = "system.now.milliseconds"
        case suspendsDevices = "system.temporarily_ignore_all_devices"
    }

    public var inputSource: String? { source?.id }
    public var suspendsDevices: Bool { self[.suspendsDevices] == .boolean(true) }
    public var facts: [String: VariableValue] { Dictionary(uniqueKeysWithValues: Fact.allCases.map { ($0.rawValue, self[$0]) }).merging(contacts.facts) { fact, _ in fact } }

    var recentApplications: [Application] { applications.isEmpty ? [Application(identifier: application)] : applications }

    public subscript(fact: Fact) -> VariableValue {
        switch fact {
        case .role: .string(element.role ?? "")
        case .subrole: .string(element.subrole ?? "")
        case .title: .string(element.title ?? "")
        case .windowTitle: .string(window ?? "")
        case .windowX: .integer(edge(\.minX))
        case .windowY: .integer(edge(\.minY))
        case .windowWidth: .integer(edge(\.width))
        case .windowHeight: .integer(edge(\.height))
        case .scrollsNaturally: .boolean(preferences.scrollsNaturally)
        case .usesStandardFunctionKeys: .boolean(preferences.usesStandardFunctionKeys)
        case .language: .string(preferences.language ?? "")
        case .milliseconds: .integer(milliseconds)
        case .suspendsDevices: variables[fact.rawValue] ?? .boolean(false)
        }
    }

    public subscript(variable name: String) -> VariableValue? { Fact(rawValue: name).map { self[$0] } ?? contacts[name] ?? variables[name] }

    private func edge(_ side: (CGRect) -> CGFloat) -> Int64 { element.windowFrame.flatMap { Int64(exactly: side($0).rounded(.towardZero)) } ?? 0 }

    public mutating func activate(_ next: Application?, among running: (Application) -> Bool = { _ in true }) {
        let history = applications.filter { $0 != next && running($0) }
        (application, applications) = (next?.identifier, [next].compactMap(\.self) + history)
    }

    public mutating func apply(_ assignment: VariableAssignment, edge: PhysicalEvent.Edge) { assignment.mutations(on: edge).forEach { apply($0, to: assignment.name) } }

    private mutating func apply(_ mutation: VariableAssignment.Mutation, to name: String) {
        switch mutation {
        case .set(let value): variables[name] = value
        case .unset: variables[name] = nil
        case .unchanged: return
        case .expression(let expression): variables[name] = .integer(expression.evaluate(in: self).flatMap { Int64(exactly: $0.rounded(.towardZero)) } ?? 0)
        case .sequence(let steps): steps.forEach { apply($0, to: name) }
        }
    }
}

// --- [PATTERNS] ------------------------------------------------------------------------

public struct TextPattern: Codable, Hashable, Sendable {
    public let source: String
    private let expression: NSRegularExpression

    public init(_ source: String) throws(InputMappingError) {
        self.source = source
        expression = try InputMappingError.catching(NSRegularExpression(pattern: source)) { (_: any Error) in .invalidPattern(source) }
    }

    public init(from decoder: any Decoder) throws(any Error) { try self.init(decoder.singleValueContainer().decode(String.self)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.singleValueContainer()
        try container.encode(source)
    }

    public func matches(_ text: String) -> Bool { expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
}

extension TextPattern? { fileprivate func accepts(_ text: String?) -> Bool { map { stated in text.map(stated.matches) == true } ?? true } }

@MemberwiseInit(.public) public struct ApplicationPattern: Codable, Hashable, Sendable {
    public var identifiers: [TextPattern] = []
    public var executables: [TextPattern] = []
    public var position = 0

    public func matches(_ applications: [RuleContext.Application]) -> Bool {
        applications.dropFirst(max(position, 0)).first.map { application in
            identifiers.contains { application.identifier.map($0.matches) == true } || executables.contains { application.executable.map($0.matches) == true }
        } == true
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct InputSourcePattern: Codable, Hashable, Sendable {
    public var language: TextPattern?
    public var id: TextPattern?
    public var modeID: TextPattern?

    public func matches(_ source: KeyboardLayout.InputSource) -> Bool { language.accepts(source.languages.first) && id.accepts(source.id) && modeID.accepts(source.modeID) }

    @MainActor public static func first(of patterns: some Sequence<Self>) -> KeyboardLayout.InputSource? {
        let sources = KeyboardLayout.InputSource.selectable
        return patterns.firstNonNil { pattern in sources.first(where: pattern.matches) }
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct DevicePattern: Codable, Hashable, Sendable {
    public enum Trait: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
        case keyboard
        case pointer
        case gamePad
        case consumerControl
        case touchBar
        case builtInKeyboard

        private static let touchBarIdentity: (vendorID: UInt32, productID: UInt32, products: [String]) = (0x05AC, 0x8600, ["Apple Internal Touch Bar", "TouchBarUserDevice"])

        static func stated(by interfaces: Set<HIDConnection.Descriptor.Identity>, isBuiltInKeyboard: Bool) -> Set<Self> {
            let usages = Set(interfaces.lazy.flatMap(\.usages))
            func reports(_ kinds: HIDUsage...) -> Bool { !usages.isDisjoint(with: kinds) }
            let (isKeyboard, isPointer) = (reports(.genericDesktop(.keyboard), .genericDesktop(.keypad)), reports(.genericDesktop(.pointer), .genericDesktop(.mouse)))
            let isGamePad = reports(.genericDesktop(.joystick), .genericDesktop(.gamepad))
            let isPlain = !isKeyboard && !isPointer && !isGamePad
            let isConsumer = isPlain && reports(.consumer(.consumerControl))
            let isTouchBar = interfaces.contains { interface in
                interface.vendorID == touchBarIdentity.vendorID && interface.productID == touchBarIdentity.productID || interface.product.map(touchBarIdentity.products.contains) == true
            }
            let isBuiltIn = isBuiltInKeyboard || interfaces.contains { interface in interface.isBuiltIn == true && interface.categories.contains(.keyboard) }
            let stated: [(trait: Self, holds: Bool)] = [
                (.keyboard, isKeyboard || isPlain && !isConsumer && reports(.consumer(.programmableButtons))), (.pointer, isPointer), (.gamePad, isGamePad), (.consumerControl, isConsumer),
                (.touchBar, isTouchBar), (.builtInKeyboard, isBuiltIn && !isTouchBar)
            ]
            return Set(stated.lazy.filter(\.holds).map(\.trait))
        }
    }

    public var vendorID: UInt32?
    public var productID: UInt32?
    public var locationID: UInt64?
    public var address: BluetoothDevice.Address?
    public var serialNumber: String?
    public var transport: String?
    public var traits: [Trait: Bool] = [:]

    public func matches(_ device: RuleContext.Device) -> Bool { traits.allSatisfy { trait, holds in device.traits.contains(trait) == holds } && device.interfaces.contains(where: matches) }

    private func matches(_ interface: HIDConnection.Descriptor.Identity) -> Bool {
        (vendorID == nil || vendorID == interface.vendorID) && (productID == nil || productID == interface.productID) && (locationID == nil || locationID == interface.locationID)
            && (serialNumber == nil || serialNumber == interface.serialNumber) && (transport == nil || transport == interface.transport?.platformName)
            && (address.map { interface.identities.contains(.address($0)) } ?? true)
    }
}

extension HIDConnection.Descriptor.Identity { var isApple: Bool { [0x05AC, 0x004C].contains(vendorID) } }

// --- [CONDITIONS] ----------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public indirect enum RuleCondition: Codable, Hashable, Sendable {
    case all([Self])
    case any([Self])
    case not(Self)
    case application(String)
    case applicationMatching(ApplicationPattern)
    case device(UUID)
    case deviceMatching(DevicePattern)
    case profile(UUID)
    case inputSource(String)
    case inputSourceMatching(InputSourcePattern)
    case window(String)
    case windowMatching(TextPattern)
    case present(UUID)
    case presentMatching(DevicePattern)
    case hour(ClosedRange<Int>)
    case variable(String, VariableValue)
    case expression(RuleExpression)
    case region(WindowRegion)
    case fingers(Int)
    case display(UInt32)
    case button(MouseButton)
    case keyboardType(KeyboardReport.StandardType)
    case changed

    public enum Group: String, CaseIterable, Hashable, Sendable {
        case allOf
        case anyOf
        case noneOf

        public func joining(_ conditions: [RuleCondition]) -> RuleCondition {
            switch self {
            case .allOf: .all(conditions)
            case .anyOf: .any(conditions)
            case .noneOf: .not(.any(conditions))
            }
        }
    }

    private enum Node {
        case all([RuleCondition])
        case any([RuleCondition])
        case not(RuleCondition)
        case leaf
    }

    public static let always = Self.all([])

    private var node: Node {
        switch self {
        case .all(let conditions): .all(conditions)
        case .any(let conditions): .any(conditions)
        case .not(let condition): .not(condition)
        case .application, .applicationMatching, .device, .deviceMatching, .profile, .inputSource, .inputSourceMatching, .window, .windowMatching, .present, .presentMatching, .hour, .variable,
            .expression, .region, .fingers, .display, .button, .keyboardType, .changed:
            .leaf
        }
    }

    public var isAlways: Bool { self == .always }

    public var grouping: (kind: Group, children: [Self])? {
        switch node {
        case .all(let conditions): (.allOf, conditions)
        case .any(let conditions): (.anyOf, conditions)
        case .not(let condition): condition[case: \.any].map { (.noneOf, $0) }
        case .leaf: nil
        }
    }

    public var group: Group {
        get { grouping?.kind ?? .allOf }
        set { self = newValue.joining(children) }
    }

    public var children: [Self] {
        get { grouping?.children ?? [self] }
        set { self = group.joining(newValue) }
    }

    public var negated: Self { self[case: \.not] ?? .not(self) }

    public var leaves: some Sequence<RuleCondition> {
        leafNodes(of: self) { condition in
            switch condition.node {
            case .all(let children), .any(let children): children
            case .not(let child): [child]
            case .leaf: nil
            }
        }
    }

    public var applications: Set<String> { Set(leaves.lazy.compactMap(Self.allCasePaths.application.extract(from:))) }

    public func mapLeaves(_ transform: (Self) -> Self) -> Self {
        switch node {
        case .all(let children): .all(children.map { $0.mapLeaves(transform) })
        case .any(let children): .any(children.map { $0.mapLeaves(transform) })
        case .not(let child): .not(child.mapLeaves(transform))
        case .leaf: transform(self)
        }
    }

    public func replacingDevice(_ prior: UUID, with id: UUID) -> Self {
        let replacements: [Self: Self] = [.device(prior): .device(id), .present(prior): .present(id)]
        return mapLeaves { replacements[$0] ?? $0 }
    }

    public func matches(_ context: RuleContext) -> Bool {
        switch self {
        case .all(let conditions): conditions.allSatisfy { $0.matches(context) }
        case .any(let conditions): conditions.contains { $0.matches(context) }
        case .expression(let expression): expression.evaluate(in: context).map { $0 != 0 } == true
        case .not(.expression(let expression)): expression.evaluate(in: context) == 0
        case .not(let condition): !condition.matches(context)
        case .application(let id): id == context.application
        case .applicationMatching(let pattern): pattern.matches(context.recentApplications)
        case .device(let id): id == context.device
        case .deviceMatching(let pattern): context.device.flatMap { context.devices[$0] }.map(pattern.matches) == true
        case .profile(let id): id == context.profile
        case .inputSource(let id): id == context.inputSource
        case .inputSourceMatching(let pattern): context.source.map(pattern.matches) == true
        case .window(let title): context.window?.localizedStandardContains(title) == true
        case .windowMatching(let pattern): context.window.map(pattern.matches) == true
        case .present(let id): context.present.contains(id)
        case .presentMatching(let pattern): context.devices.values.contains(where: pattern.matches)
        case .hour(let hours): context.hour.map(hours.contains) == true
        case .variable(let name, let value): (context[variable: name] ?? 0) == value
        case .region(let region): region == context.region
        case .fingers(let count): count == context.fingers
        case .display(let id): id == context.display
        case .button(let button): context.buttons.contains(button)
        case .keyboardType(let type): type == context.keyboardType
        case .changed: context.isChanged
        }
    }
}

// --- [VARIABLES] -----------------------------------------------------------------------

@CasePathable public enum VariableValue: Codable, Hashable, Sendable, Comparable, ExpressibleByIntegerLiteral, CustomStringConvertible {
    case integer(Int64)
    case boolean(Bool)
    case string(String)

    public enum Kind: CaseIterable, Hashable, Sendable {
        case integer
        case boolean
        case string

        public var defaultValue: VariableValue {
            switch self {
            case .integer: .integer(0)
            case .boolean: .boolean(false)
            case .string: .string("")
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .integer: .integer
        case .boolean: .boolean
        case .string: .string
        }
    }

    public init(integerLiteral value: Int64) { self = .integer(value) }

    public var description: String {
        switch self {
        case .integer(let value): String(value)
        case .boolean(let value): String(value)
        case .string(let value): value
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.integer(let x), .integer(let y)): x < y
        case (.boolean(let x), .boolean(let y)): !x && y
        case (.string(let x), .string(let y)): x < y
        case (.integer, _), (.boolean, .string): true
        case (.string, _), (.boolean, .integer): false
        }
    }
}

@MemberwiseInit(.public) public struct VariableAssignment: Codable, Hashable, Sendable {
    @CasePathable public enum Mutation: Codable, Hashable, Sendable {
        case set(VariableValue)
        case expression(RuleExpression)
        case unset
        case unchanged
        case sequence([Self])
    }

    public var name: String
    public var down: Mutation
    public var up: Mutation? = nil

    func mutations(on edge: PhysicalEvent.Edge) -> [Mutation] {
        switch (down, edge) {
        case (.unset, .up), (.unset, .cancel): []
        case (.unset, .down), (.unset, .pulse), (.unset, .change): [.unset]
        case (_, .pulse), (_, .change): [down, up].compactMap(\.self)
        case (_, .down): [down]
        case (_, .up), (_, .cancel): [up].compactMap(\.self)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func leafNodes<Node>(of root: Node, children: @escaping (Node) -> [Node]?) -> some Sequence<Node> {
    sequence(state: [root]) { stack -> Node?? in
        stack.popLast().map { node in
            switch children(node) {
            case let branch?:
                stack.append(contentsOf: branch.reversed())
                return nil
            case nil: return node
            }
        }
    }.compacted()
}
