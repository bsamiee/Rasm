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
            switch type {
            case .keyDown, .keyUp: CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)).map { code in (.key(code), type == .keyDown ? .down : .up) }
            default:
                switch MouseButton.Change(type, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber)) {
                case .button(let button, let phase): (.button(button), phase)
                default: nil
                }
            }
        }

        func applying(_ phase: MouseButton.Phase, to event: CGEvent) -> CGEvent? {
            switch (self, phase) {
            case (.key, .dragged): return nil
            case _ where Self.change(event.type, event).map({ $0.control == self && $0.phase == phase }) == true: return event
            default:
                let replacement = event.copy() ?? event
                switch self {
                case .key(let code):
                    replacement.type = phase == .up ? .keyUp : .keyDown
                    replacement.setIntegerValueField(.keyboardEventKeycode, value: Int64(code))
                case .button(let button):
                    let types = button.eventTypes
                    replacement.type = phase == .up ? types.up : phase == .dragged ? types.dragged : types.down
                    replacement.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
                }
                return replacement
            }
        }
    }

    struct Press: Hashable, Sendable {
        let control: Control
        let sender: UInt64?

        var isButton: Bool {
            switch control {
            case .button: true
            case .key: false
            }
        }

        func involvesButton(_ capture: Capture) -> Bool {
            switch (control, capture.target) {
            case (.button, _), (_, .button): true
            default: false
            }
        }
    }

    enum Input: Sendable {
        case press(Press, MouseButton.Phase)
        case wheel(WheelEvent.Timing, UInt64?)
        case swipe(DockSwipe)
        case gesture(UInt64?)
        case flags
        case cancelled
        case other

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
        private var swipes: [GestureSender: (motion: DockSwipe.Motion, index: Int)] = [:]

        func capturedKey(_ code: CGKeyCode) -> Bool { presses.contains { press, held in held.owner != nil && (press.control == .key(code) || held.target == .key(code)) } }

        mutating func cancel(preservingDesktop: Bool) {
            presses = preservingDesktop ? presses.compactMapValues { held in held.owner == .desktop ? Capture(owner: .desktop, target: held.target) : nil } : [:]
            swipes.removeAll(keepingCapacity: true)
        }

        func capture(of input: Input, in machine: TapRouterState, at now: Duration) -> Capture {
            switch input {
            case .press(let press, .down) where press.isButton: return Capture()
            case .press(let press, let phase):
                var held = presses[press] ?? Capture()
                let control = held.target ?? press.control
                held.owner = held.owner ?? (machine.owns(control, during: phase) ? .desktop : nil)
                return held
            case .wheel(let timing, let sender): return Capture(owner: machine.replay.owner(of: timing, sender: sender, policy: machine.policy.wheelRouting))
            case .swipe(let swipe):
                let sender = machine.context.gestureSenders[swipe.senderID]
                let held = sender.flatMap { swipes[$0] }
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

        mutating func record(_ input: Input, capture: Capture, output: Output, sample: TapEventSample?, in machine: inout TapRouterState) {
            switch input {
            case .press(let press, .up):
                let held = presses.removeValue(forKey: press)
                switch (held?.owner, held?.target ?? press.control) {
                case (nil, .key(let code)) where sample?.kind != .keyUp || sample?.keyCode != code: machine.releaseUnclaimed(code)
                default: break
                }
            case .press(let press, .down) where !capture.observers.isEmpty && (press.isButton || presses[press] == nil):
                let target = output.routed.flatMap { event in Control.change(event.type, event)?.control } ?? output.owner.flatMap { capture.observers[$0]?.input }
                let owner = output.owner.map(Owner.filter) ?? (target.map(machine.captured) == true ? .desktop : nil)
                presses[press] = Capture(owner: owner, target: target, observers: capture.observers)
            case .wheel(let timing, let sender): machine.replay.filtered(timing, sender: sender, by: output.owner, policy: machine.policy.wheelRouting)
            case .swipe(let swipe):
                switch machine.context.gestureSenders[swipe.senderID] {
                case let sender? where swipe.phase == .began || swipe.phase.isTerminal: swipes[sender] = swipe.phase.isTerminal ? nil : output.owner.map { index in (swipe.motion, index) }
                default: break
                }
            default: break
            }
        }

        mutating func cancelButtons(in machine: inout TapRouterState) {
            let cancelled = presses.filter { $0.key.involvesButton($0.value) }
            cancelled.keys.forEach { press in
                let held = presses.removeValue(forKey: press)
                switch (held?.owner, held?.target) {
                case (.desktop, .key(let code)), (nil, .key(let code)): machine.cancelKey(code)
                default: break
                }
            }
        }

        mutating func retireSenders(except senders: [UInt64: GestureSender]) { swipes = swipes.filter { sender, _ in senders[sender.id] == sender } }
    }

    private let filters: [WindowController.InputFilter]
    private let excluded: Set<Int64>
    let mask: CGEventMask

    init(_ filters: [WindowController.InputFilter]) {
        self.filters = filters
        excluded = Set(filters.flatMap(\.excludingSourceUserData))
        let kinds = filters.reduce(CGEventMask.zero) { mask, filter in mask | filter.mask }
        let presses = CGEventType.keyDown.isIncluded(in: kinds) ? kinds | 1 << CGEventType.keyUp.rawValue : kinds
        mask = [MouseButton.left, .right, .center].reduce(presses) { mask, button in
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
        let phase: MouseButton.Phase? =
            switch input {
            case .press(_, let phase): phase
            default: nil
            }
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
                default: prior.routed != nil && matches
                }
            let control = opening && receives ? Control.change(incoming.type, incoming)?.control : nil
            let next = receives ? entry.element.filter(incoming.type, incoming) : incoming
            switch control {
            case let control?: capture.observers[entry.index] = (control, next.flatMap { Control.change($0.type, $0)?.control } ?? control)
            case nil: break
            }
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
        default: output
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventType {
    var isMouseCancellation: Bool { rawValue == NSEvent.EventType.mouseCancelled.rawValue }
    func isIncluded(in mask: CGEventMask) -> Bool { mask & 1 << rawValue != 0 }
}
