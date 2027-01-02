internal import CoreGraphics
public import CoreHID
internal import Foundation
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FunctionKeys<Action: Codable & Hashable & Sendable>: Sendable {
    public var areStandard: Bool = false
    public var launches: [HIDUsage: Action] = [:]

    var launching: MappingRule<Action> {
        MappingRule(
            id: UUID(.generic(0, 0)),
            bindings: launches.map { usage, action in
                TriggerBinding(id: UUID(usage), trigger: Trigger(usage), mandatoryAny: true, stage: .functionKeys, allowed: nil, isExclusive: false, outputs: [.init(id: UUID(usage), action: action)])
            })
    }
}

public enum LaunchKey: CaseIterable, Sendable {
    case music
    case wordProcessor
    case textEditor
    case spreadsheet
    case presentation
    case mail
    case calculator
    case files
    case browser
    case dictionary

    public var usage: HIDUsage {
        switch self {
        case .music: .consumer(.alConsumerControlConfiguration)
        case .wordProcessor: .consumer(.alWordProcessor)
        case .textEditor: .consumer(.alTextEditor)
        case .spreadsheet: .consumer(.alSpreadsheet)
        case .presentation: .consumer(.alPresentationApp)
        case .mail: .consumer(.alEmailReader)
        case .calculator: .consumer(.alCalculator)
        case .files: .consumer(.alLocalMachineBrowser)
        case .browser: .consumer(.alInternetBrowser)
        case .dictionary: .consumer(.alDictionary)
        }
    }
}

// --- [LAYER] ---------------------------------------------------------------------------

extension RuleSnapshot<KeyboardRemapper.Output> {
    func functionLayer(standard: Bool) -> Self {
        let layered = rules.map { rule in rule.withBindings(rule.bindings.map { $0.stage == .functionKeys ? $0.functioning(standard: standard) : $0 }) }
        let standing = HIDUsage.functionKeys.map { key, _ in Self.row(key, to: key, required: .maskSecondaryFn, flags: .maskSecondaryFn) }
        let defaults = HIDUsage.functionKeys.map { key, legend in Self.row(key, to: legend).functioning(standard: standard) }
        let lock = Self.row(.consumer(.menu), to: .consumer(.alTerminalLockOrScreensaver))
        return Self(rules: layered + [MappingRule(id: UUID(.generic(0, 1)), bindings: (standard ? [] : standing) + defaults + [lock])], timing: timing)
    }

    private static func row(_ key: HIDUsage, to output: HIDUsage, required: CGEventFlags = [], flags: CGEventFlags = []) -> TriggerBinding<KeyboardRemapper.Output> {
        let id = UUID(key, standing: !required.isEmpty)
        return TriggerBinding(
            id: id, trigger: Trigger(key), stage: .functionKeys, required: required, allowed: nil, isExclusive: false,
            outputs: [.init(id: id, action: .key(page: output.page, usage: output.usage ?? 0), flags: flags)])
    }
}

extension TriggerBinding<KeyboardRemapper.Output> {
    fileprivate func functioning(standard: Bool) -> Self {
        let isFunctionKey = trigger.usage?.isFunctionKey == true
        let others = CGEventFlags(Set(Modifier.allCases).subtracting([.function])).union(.maskAlphaShift)
        var row = self
        row.required = standard ? .maskSecondaryFn : []
        row.allowed = isFunctionKey && !standard ? others : nil
        row.condition = .all([condition, .not(.any([.changed, .deviceMatching(DevicePattern(traits: [.touchBar: true]))]))])
        row.outputs = outputs.map { output in
            var next = output
            let isStandardOutput = output.action.trigger?.usage?.isFunctionKey == true
            next.flags = output.flags.union(isStandardOutput == standard ? [] : .maskSecondaryFn)
            return next
        }
        return row
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDUsage {
    private static let functionRange = KeyboardOrKeypadUsage.keyboardF1.rawValue...KeyboardOrKeypadUsage.keyboardF12.rawValue
    fileprivate static let functionKeys: [(key: HIDUsage, legend: HIDUsage)] = zip(
        functionRange,
        [
            .consumer(.displayBrightnessDecrement), .consumer(.displayBrightnessIncrement), .generic(0xFF01, 0x10), .generic(0xFF01, 0x01), .consumer(.voiceCommand),
            .genericDesktop(.systemDoNotDisturb), .consumer(.rewind), .consumer(.playOrPause), .consumer(.fastForward), .consumer(.mute), .consumer(.volumeDecrement), .consumer(.volumeIncrement)
        ] as [HIDUsage]
    ).map { (HIDUsage(page: KeyboardOrKeypadUsage.page, usage: $0), $1) }

    var isFunctionKey: Bool { page == KeyboardOrKeypadUsage.page && usage.map(Self.functionRange.contains) == true }
}

extension UUID {
    fileprivate init(_ usage: HIDUsage, standing: Bool = false) {
        let (page, code) = (usage.page, usage.usage ?? 0)
        func bytes(_ value: UInt16) -> (UInt8, UInt8) { (UInt8(value >> 8), UInt8(truncatingIfNeeded: value)) }
        self.init(uuid: (0, 0, 0, 0, 0, 0, 0x80, 0, 0x80, standing ? 1 : 0, 0, 0, bytes(page).0, bytes(page).1, bytes(code).0, bytes(code).1))
    }
}
