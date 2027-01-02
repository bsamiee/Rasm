internal import Algorithms
internal import AppKit
public import CoreGraphics
internal import MemberwiseInit
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

extension WindowController {
    @MemberwiseInit(.public) public struct InputFilter: Sendable {
        public static var gestureMask: CGEventMask { CGEventMask(NSEvent.EventTypeMask.gesture.union(.scrollWheel).rawValue) | 1 << DockSwipe.eventType.rawValue }

        @Init(.public) fileprivate let mask: CGEventMask
        @Init(.public, default: []) fileprivate let excludingSourceUserData: Set<Int64>
        @Init(.public, default: {}) fileprivate let cancel: @Sendable () -> Void
        @Init(.public) fileprivate let filter: @Sendable (CGEventType, CGEvent) -> CGEvent?
    }
}

struct TapFilters: Sendable {
    enum Control: Hashable, Sendable {
        case key(CGKeyCode)
        case button(MouseButton)

        static func change(_ type: CGEventType, _ event: CGEvent) -> (control: Self, phase: MouseButton.Phase)? {
            switch (event.keyCode(of: type), MouseButton.Change(type, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber))) {
            case (let code?, _): type == .flagsChanged ? nil : (.key(code), type == .keyDown ? .down : .up)
            case (nil, .button(let button, let phase)?): (.button(button), phase)
            case (nil, .cancelled?), (nil, nil): nil
            }
        }

        var isButton: Bool {
            switch self {
            case .button: true
            case .key: false
            }
        }

        func applying(_ phase: MouseButton.Phase, to event: CGEvent) -> CGEvent? {
            let isApplied = Self.change(event.type, event).map { change in change == (self, phase) } == true
            let replacement: (type: CGEventType, field: CGEventField, value: Int64)? =
                switch (self, phase) {
                case (.key, .dragged): nil
                case (.key(let code), .down), (.key(let code), .up): (phase == .up ? .keyUp : .keyDown, .keyboardEventKeycode, Int64(code))
                case (.button(let button), _): (button.eventType(for: phase), .mouseEventButtonNumber, Int64(button.rawValue))
                }
            return replacement.map { type, field, value in
                let copy = isApplied ? event : event.copy() ?? event
                copy.type = type
                copy.setIntegerValueField(field, value: value)
                return copy
            }
        }
    }

    struct Press: Hashable, Sendable {
        let control: Control
        let sender: UInt64?

        func involvesButton(_ capture: Capture) -> Bool { control.isButton || capture.target?.isButton == true }
    }

    enum Input: Sendable {
        case press(Press, MouseButton.Phase)
        case wheel(WheelEvent.Timing, UInt64?)
        case swipe(DockSwipe)
        case gesture(UInt64?)
        case flags
        case cancelled
        case other

        var traits: (phase: MouseButton.Phase?, wheelSender: UInt64?) {
            switch self {
            case .press(_, let phase): (phase, nil)
            case .wheel(_, let sender): (nil, sender)
            case .swipe, .gesture, .flags, .cancelled, .other: (nil, nil)
            }
        }

        init(_ type: CGEventType, _ event: CGEvent, at now: Duration) {
            self =
                switch type {
                case .flagsChanged: .flags
                case _ where type.isMouseCancellation: .cancelled
                case .scrollWheel: WheelEvent.Timing(scrollEvent: event, readAt: now).map { timing in .wheel(timing, event.senderID) } ?? .other
                case DockSwipe.eventType: DockSwipe(event).map(Self.swipe) ?? .gesture(nil)
                case _ where type.rawValue == NSEvent.EventType.gesture.rawValue: .gesture(event.getIntegerValueField(.eventSourceUnixProcessID) == 0 ? event.senderID : nil)
                case .mouseMoved: .other
                default: Control.change(type, event).map { control, phase in .press(Press(control: control, sender: event.senderID), phase) } ?? .other
                }
        }
    }

    enum Owner: Equatable, Sendable {
        case filter(Int)
        case desktop
    }

    struct Capture: Sendable {
        var owner: Owner?
        var target: Control?
        var sender: GestureSender?
        var observers: [Int: (input: Control, output: Control)] = [:]
    }

    struct Output {
        var event: CGEvent?
        var owner: Int?
        var excluded = false

        var routed: CGEvent? { owner == nil && !excluded ? event : nil }
    }

    struct Captures: Sendable {
        private var presses: [Press: Capture] = [:]
        private var swipes: [GestureSender?: (motion: DockSwipe.Motion, index: Int)] = [:]

        func capturedKey(_ code: CGKeyCode) -> Bool { presses.contains { press, held in held.owner != nil && (press.control == .key(code) || held.target == .key(code)) } }

        mutating func cancel(preservingDesktop: Bool) {
            presses = preservingDesktop ? presses.compactMapValues { held in held.owner == .desktop ? Capture(owner: .desktop, target: held.target) : nil } : [:]
            swipes.removeAll(keepingCapacity: true)
        }

        func capture(of input: Input, in machine: TapRouterState, at now: Duration) -> Capture {
            switch input {
            case .press(let press, .down) where press.control.isButton: return Capture()
            case .press(let press, let phase):
                var held = presses[press] ?? Capture()
                let control = held.target ?? press.control
                held.owner = held.owner ?? (machine.owns(control, during: phase) ? .desktop : nil)
                return held
            case .wheel(let timing, let sender): return Capture(owner: machine.replay.owner(of: timing, sender: sender, policy: machine.policy.wheelRouting))
            case .swipe(let swipe):
                let sender = machine.context.gestureSenders[swipe.senderID]
                let held = swipes[sender]
                let index = held.flatMap { motion, index in swipe.phase != .began && motion == swipe.motion ? index : nil }
                return Capture(owner: index.map(Owner.filter) ?? (machine.owns(swipe, at: now) ? .desktop : nil), sender: sender)
            case .gesture(let id): return Capture(sender: id.flatMap { machine.context.gestureSenders[$0] })
            case .flags: return Capture(owner: machine.ownsFlags ? .desktop : nil)
            case .cancelled:
                let observers = presses.lazy.filter { $0.key.involvesButton($0.value) }.flatMap { $0.value.observers }
                return Capture(observers: Dictionary(observers.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first }))
            case .other: return Capture()
            }
        }

        mutating func record(_ input: Input?, capture: Capture, output: Output, sample: TapEventSample?, in machine: inout TapRouterState) {
            switch input {
            case .press(let press, .up):
                let held = presses.removeValue(forKey: press)
                switch (held?.owner, held?.target ?? press.control) {
                case (nil, .key(let code)) where (sample?.kind != .keyUp || sample?.keyCode != code) && !machine.captured(.key(code)): machine.cancelKey(code)
                case (nil, .key), (nil, .button), (.some, _): return
                }
            case .press(let press, .down) where !capture.observers.isEmpty && (press.control.isButton || presses[press] == nil):
                let target = output.routed.flatMap { event in Control.change(event.type, event)?.control } ?? output.owner.flatMap { index in capture.observers[index]?.input }
                let owner = output.owner.map(Owner.filter) ?? (target.map(machine.captured) == true ? .desktop : nil)
                presses[press] = Capture(owner: owner, target: target, observers: capture.observers)
            case .wheel(let timing, let sender): machine.replay.filtered(timing, sender: sender, by: output.owner, policy: machine.policy.wheelRouting)
            case .swipe(let swipe):
                let sender = machine.context.gestureSenders[swipe.senderID]
                let held = swipe.phase == .began ? output.owner.map { index in (swipe.motion, index) } : swipe.phase.isTerminal ? nil : swipes[sender]
                swipes[sender] = held
            case .press, .gesture, .flags, .cancelled, .other, nil: return
            }
        }

        mutating func cancelButtons(after change: MouseButton.Change?, in machine: inout TapRouterState) {
            let cancelled = change == .cancelled ? presses.filter { press, held in press.involvesButton(held) } : [:]
            cancelled.forEach { press, held in
                presses[press] = nil
                switch (held.owner, held.target) {
                case (.desktop, .key(let code)?), (nil, .key(let code)?): machine.cancelKey(code)
                case (.filter, _), (_, .button?), (_, nil): return
                }
            }
        }

        mutating func retireSenders(except senders: [UInt64: GestureSender]) { swipes = swipes.filter { sender, _ in sender.map { sender in senders[sender.id] == sender } == true } }
    }

    private let filters: [WindowController.InputFilter]
    private let excluded: Set<Int64>
    let mask: CGEventMask

    init(_ filters: [WindowController.InputFilter]) {
        self.filters = filters
        excluded = Set(filters.flatMap(\.excludingSourceUserData))
        let kinds = filters.reduce(CGEventMask.zero) { mask, filter in mask | filter.mask }
        let presses = CGEventType.keyDown.isIncluded(in: kinds) ? kinds | 1 << CGEventType.keyUp.rawValue : kinds
        mask = MouseButton.standard.reduce(presses) { mask, button in
            button.eventTypes.down.isIncluded(in: kinds) ? mask | button.eventMask | CGEventMask(NSEvent.EventTypeMask.mouseCancelled.rawValue) : mask
        }
    }

    func excludes(_ tag: Int64) -> Bool { tag == EventTapClient.replayMarker || excluded.contains(tag) }

    func cancel() { filters.forEach { filter in filter.cancel() } }

    func apply(_ event: CGEvent, input: Input, to capture: inout Capture) -> Output {
        let owner = capture.owner
        let limit: Int =
            switch owner {
            case .filter(let index): filters.index(after: index)
            case .desktop, nil: filters.endIndex
            }
        let phase = input.traits.phase
        let opening = phase == .down && capture.observers.isEmpty && owner == nil
        let output = filters[..<limit].indexed().reduce(Output(event: event)) { prior, entry in
            let observer = capture.observers[entry.index]
            let current = prior.routed ?? event
            let incoming = phase.flatMap { observer?.input.applying($0, to: current) } ?? current
            let matches = incoming.type.isIncluded(in: entry.element.mask)
            let receives: Bool =
                switch (input, owner) {
                case (_, .filter(entry.index)): true
                case (.cancelled, _): observer != nil || prior.routed != nil && matches
                case (.press(_, .up), _) where observer != nil: true
                case (.press, .some): observer != nil && matches
                case (.swipe, .some): false
                case (.press, nil), (.swipe, nil), (.wheel, _), (.gesture, _), (.flags, _), (.other, _): prior.routed != nil && matches
                }
            let control = opening && receives ? Control.change(incoming.type, incoming)?.control : nil
            let next = receives ? entry.element.filter(incoming.type, incoming) : incoming
            capture.observers[entry.index] = control.map { control in (control, next.flatMap { Control.change($0.type, $0)?.control } ?? control) } ?? observer
            switch (input, owner) {
            case (_, .filter(entry.index)): return Output(event: next, owner: entry.index)
            case _ where prior.routed == nil: return prior
            case (_, nil) where next == nil: return Output(event: nil, owner: entry.index)
            case _ where receives && next.map({ excludes($0.getIntegerValueField(.eventSourceUserData)) }) == true: return Output(event: next, excluded: true)
            case (.wheel(let timing, _), .some):
                let compatible = next.flatMap { WheelEvent.Timing(scrollEvent: $0, readAt: timing.timestamp) }?.stage == timing.stage
                return compatible ? Output(event: next) : prior
            case (.flags, .desktop): return Output(event: next)
            default:
                let continued = next ?? incoming
                return Output(event: phase.flatMap { observer?.output.applying($0, to: continued) } ?? continued)
            }
        }
        return switch (phase, capture.target, output.routed) {
        case (let phase?, let target?, let value?): Output(event: target.applying(phase, to: value))
        case (nil, _, _), (_, nil, _), (_, _, nil): output
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventType {
    var isMouseCancellation: Bool { rawValue == NSEvent.EventType.mouseCancelled.rawValue }
    var isPointerMovement: Bool { self == .mouseMoved || MouseButton.standard.contains { button in button.eventTypes.dragged == self } }
    var isDisableNotice: Bool { self == .tapDisabledByTimeout || self == .tapDisabledByUserInput }

    func isIncluded(in mask: CGEventMask) -> Bool { mask & 1 << rawValue != 0 }
}

extension CGEvent {
    func keyCode(of type: CGEventType) -> CGKeyCode? { type == .keyDown || type == .keyUp || type == .flagsChanged ? CGKeyCode(exactly: getIntegerValueField(.keyboardEventKeycode)) : nil }
}
