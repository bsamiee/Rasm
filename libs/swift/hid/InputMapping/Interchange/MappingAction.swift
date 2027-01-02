internal import CoreGraphics
internal import CoreHID
public import Encoding
internal import Foundation
public import Keyboard
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public enum MappingAction: Codable, Hashable, Sendable {
    case usage(page: UInt16, usage: UInt16)
    case button(MouseButton)
    case pointer(KeyboardRemapper.MouseKey)
    case motion(KeyboardRemapper.MotionTransform)
    case scroll(KeyboardRemapper.MotionScroll)
    case input
    case variable(VariableAssignment)
    case light(Bool?)
    case sticky(UsageName.Flag, StickyChange)
    case shell(String)
    case inputSource([InputSourcePattern])
    case notification(id: String, text: String, duration: Duration?)
    case userCommand(endpoint: String?, payload: JSONValue)
    case doubleClick(button: MouseButton)
    case sleep(delay: Duration)
    case open(Application)
    case position(x: Coordinate, y: Coordinate, screen: Int?, relativeTo: Origin, fallback: Fallback)

    public enum Application: Codable, Hashable, Sendable {
        case identifier(String)
        case path(String)
        case history(index: Int, excluding: ApplicationPattern)
    }

    public enum Coordinate: Codable, Hashable, Sendable {
        case points(Int)
        case percent(Int)
    }

    public enum Origin: String, Codable, Sendable {
        case screen
        case focusedWindow = "focused_window"
    }

    public enum Fallback: String, Codable, Sendable {
        case stay = "none"
        case screen
    }

    public var output: KeyboardRemapper.Output {
        switch self {
        case .usage(let page, let usage): .key(page: page, usage: usage)
        case .button(let button): .pointer(.init(buttons: [button]))
        case .pointer(let mouse): .pointer(mouse)
        case .motion(let transform): .motion(transform)
        case .scroll(let scroll): .scroll(scroll)
        case .input: .input
        case .variable(let assignment): .variable(assignment)
        case .light(let state): .light(state)
        case .sticky(.capsLock, let change): .stickyKeys([Trigger(HIDUsage.keyboardOrKeypad(.keyboardCapsLock))], change)
        case .sticky(.modifier(let modifier, let side), let change): .sticky([modifier], on: side, change: change)
        case .sticky(.any, _): .deferred
        case .shell, .inputSource, .notification, .userCommand, .doubleClick, .sleep, .open, .position: .deferred
        }
    }
}

// --- [EVENTS] --------------------------------------------------------------------------

extension MappingValue {
    enum Event: RawRepresentable {
        case usage(UsageName.Page)
        case special(Special)

        enum Special: String {
            case any, simultaneous
            case control = "logitech_hidpp_button"
            case input = "from_event"
            case shell = "shell_command"
            case userCommand = "send_user_command"
            case source = "select_input_source"
            case variable = "set_variable"
            case notification = "set_notification_message"
            case light = "set_caps_lock_led"
            case mouse = "mouse_key"
            case sticky = "sticky_modifier"
            case software = "software_function"
        }

        init?(rawValue: String) {
            switch (UsageName.Page(rawValue: rawValue), Special(rawValue: rawValue)) {
            case (let page?, _): self = .usage(page)
            case (_, let kind?): self = .special(kind)
            case (nil, nil): return nil
            }
        }

        var rawValue: String {
            switch self {
            case .usage(let page): page.rawValue
            case .special(let kind): kind.rawValue
            }
        }
    }

    func usage(on page: UsageName.Page) throws(MappingRefusal) -> UsageName {
        switch value {
        case .string: try named { page.names[$0] }
        default: try UsageName(page: page, usage: integer())
        }
    }

    var modifiers: [UsageName.Flag] { get throws(MappingRefusal) { try entries(singleton: true).map { item throws(MappingRefusal) in try item.named { UsageName.Flag.names[$0] } } } }

    enum Operation: String { case set, unset }

    static let lights: [String: MappingAction] = ["on": .light(true), "off": .light(false), "auto": .light(nil)]
    static let mouseCountsPerStep = 128.0

    private var assignment: VariableAssignment {
        get throws(MappingRefusal) {
            _ = try record(allowing: [.type, .name, .value, .keyUpValue, .expression, .keyUpExpression])
            let name = try field(.name).string
            func change(_ literal: MappingField, _ formula: MappingField) throws(MappingRefusal) -> VariableAssignment.Mutation? {
                let value = try self[literal]?.variable
                let program = try self[formula]?.expression
                switch (value, program) {
                case (let value?, let program?): return .sequence([.set(value), .expression(program)])
                case (let value?, nil): return .set(value)
                case (nil, let program?): return .expression(program)
                case (nil, nil): return nil
                }
            }
            switch try self[.type]?.choice(Operation.self) ?? .set {
            case .unset: return VariableAssignment(name: name, down: .unset)
            case .set:
                let down = try change(.value, .expression)
                let up = try change(.keyUpValue, .keyUpExpression)
                try MappingRefusal.require(down != nil || up != nil, refusal(.missing))
                return VariableAssignment(name: name, down: down ?? .unchanged, up: up)
            }
        }
    }

    enum Software: String {
        case click = "cg_event_double_click"
        case sleep = "iokit_power_management_sleep_system"
        case open = "open_application"
        case position = "set_mouse_cursor_position"
    }

    private var coordinate: MappingAction.Coordinate {
        get throws(MappingRefusal) {
            switch value {
            case .string(let text) where text.last == "%":
                let fraction = try MappingRefusal.require(Int(text.dropLast()), or: refusal(.malformed))
                return .percent(fraction)
            default: return try .points(integer())
            }
        }
    }

    private var software: MappingAction {
        get throws(MappingRefusal) {
            let (kind, item) = try selected(Software.self)
            switch kind {
            case .click:
                _ = try item.record(allowing: [.button])
                let button = try item[.button]?.integer(UInt32.self) ?? 0
                return try .doubleClick(
                    button: MappingRefusal.require(CGMouseButton(rawValue: button).flatMap(MouseButton.init), or: MappingRefusal(item.path + [MappingField.button.rawValue], .malformed)))
            case .sleep:
                _ = try item.record(allowing: [.delayMilliseconds])
                return try .sleep(delay: item[.delayMilliseconds]?.duration ?? .milliseconds(500))
            case .open:
                let bundles = MappingField.excludedBundles
                let paths = MappingField.excludedPaths
                _ = try item.record(allowing: [.bundleIdentifier, .filePath, .historyIndex, bundles, paths])
                switch (item[.bundleIdentifier], item[.filePath]) {
                case (let bundle?, _): return try .open(.identifier(bundle.string))
                case (nil, let file?): return try .open(.path(file.string))
                case (nil, nil):
                    let excluded = try ApplicationPattern(identifiers: item.patterns(bundles), executables: item.patterns(paths))
                    return try .open(.history(index: item.field(.historyIndex).integer(), excluding: excluded))
                }
            case .position:
                _ = try item.record(allowing: [.x, .y, .screen, .relativeTo, .fallbackTo])
                return try .position(
                    x: item[.x]?.coordinate ?? .points(0), y: item[.y]?.coordinate ?? .points(0), screen: item[.screen]?.integer(),
                    relativeTo: item[.relativeTo]?.choice(MappingAction.Origin.self) ?? .screen, fallback: item[.fallbackTo]?.choice(MappingAction.Fallback.self) ?? .stay)
            }
        }
    }

    var duration: Duration { get throws(MappingRefusal) { try .milliseconds(integer(Int.self)) } }

    private var sticky: MappingAction {
        get throws(MappingRefusal) {
            let keys = try record()
            let key = try MappingRefusal.require(keys.keys.first, or: refusal(.missing))
            try MappingRefusal.require(keys.count == 1, refusal(.conflicting))
            let flag = try MappingRefusal.require(UsageName.Flag.names[key], or: refusal(.unknownName(key)))
            let change = try field(key).choice(StickyChange.self)
            switch flag {
            case .capsLock, .modifier(_, .left), .modifier(_, .right), .modifier(.function, .any): return .sticky(flag, change)
            default: throw refusal(.unsupported)
            }
        }
    }

    private var action: MappingAction {
        get throws(MappingRefusal) {
            let common: Set<MappingField> = [.modifiers, .conditions, .description, .hold, .held, .repetition, .lazy, .halt]
            let (event, item) = try selected(Event.self, allowing: common)
            switch event {
            case .usage(let page):
                let code = try item.usage(on: page)
                switch code.page {
                case .button:
                    let button = try MappingRefusal.require(MouseButton(code.hid), or: item.refusal(.malformed))
                    return .button(button)
                default: return .usage(page: code.page.code, usage: code.usage)
                }
            case .special(.input):
                try MappingRefusal.require(item.boolean, item.refusal(.malformed))
                return .input
            case .special(.shell): return try .shell(item.string)
            case .special(.source): return try .inputSource(item.entries(singleton: true).map { source throws(MappingRefusal) in try source.inputSource })
            case .special(.variable): return try .variable(item.assignment)
            case .special(.light): return try item.named { Self.lights[$0] }
            case .special(.sticky): return try item.sticky
            case .special(.software): return try item.software
            case .special(.userCommand):
                _ = try item.record(allowing: [.endpoint, .payload])
                return try .userCommand(endpoint: item[.endpoint]?.string, payload: item.field(.payload).value)
            case .special(.notification):
                _ = try item.record(allowing: [.id, .text, .duration])
                return try .notification(id: item.field(.id).string, text: item.field(.text).string, duration: item[.duration]?.duration)
            case .special(.mouse):
                _ = try item.record(allowing: [.x, .y, .horizontalWheel, .verticalWheel, .speedMultiplier])
                let xy = try SIMD2(item[.x]?.number ?? 0, item[.y]?.number ?? 0)
                let wheel = try SIMD2(item[.horizontalWheel]?.number ?? 0, item[.verticalWheel]?.number ?? 0)
                return try .pointer(.init(movement: xy / Self.mouseCountsPerStep, wheel: wheel / Self.mouseCountsPerStep, speed: item[.speedMultiplier]?.number ?? 1))
            case .special(.any), .special(.control), .special(.simultaneous): throw item.refusal(.unsupported)
            }
        }
    }

    func outputs(_ phase: BindingPhase, otherKeys: [EventPattern] = [], group: Int = 0) throws(MappingRefusal) -> [TriggerBinding<MappingAction>.Output] {
        try entries(singleton: true).map { item throws(MappingRefusal) in
            let modifiers = try item[.modifiers]?.modifiers ?? []
            let hold = try (item[.hold] ?? item[.held])?.duration ?? .zero
            return try TriggerBinding<MappingAction>.Output(
                phase: phase, action: item.action, flags: CGEventFlags(modifiers.map(\.destination.flags)), condition: item.conditions, hold: hold, lazy: item[.lazy]?.boolean ?? false,
                halt: item[.halt]?.boolean ?? false, taps: item[.repetition]?.boolean == false, otherKeys: otherKeys, group: group)
        }
    }
}
