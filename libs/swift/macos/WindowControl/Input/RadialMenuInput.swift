internal import CasePathsCore
internal import CoreGraphics
public import Foundation
public import InputMapping
public import Interface
internal import Keyboard
internal import Pointer
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class RadialMenuInput<ID: Hashable & Sendable>: Sendable {
    private struct Capture: Sendable {
        var source: (trigger: Trigger?, device: UUID?)?
        var generation: UInt64 = 0
        var held: [PhysicalEvent.Source: UInt64] = [:]

        mutating func receive(_ input: PhysicalEvent, during opening: UInt64?, mapped: RadialMenuSession<ID>.Input?) -> (consumed: Bool, event: RadialMenuSession<ID>.Input?) {
            let key = PhysicalEvent.Source(input)
            switch (input.edge, source) {
            case (.up, _), (.cancel, _):
                let tracked = held.removeValue(forKey: key)
                let wheel = input.trigger.is(\.wheel) && source != nil && opening == generation
                return (tracked != nil || wheel, source != nil && opening == generation && (tracked == generation || wheel) ? mapped : nil)
            case (_, nil): return (false, nil)
            case _ where opening != generation: return (false, nil)
            case (.down, let source?) where input.trigger == source.trigger && input.device == source.device:
                held[key] = generation
                return (true, .cancel)
            case (.down, _) where mapped != nil:
                held[key] = generation
                return (true, mapped)
            case (.down, _), (.change, _), (.pulse, _): return (mapped != nil, mapped)
            }
        }
    }

    private let capture = Mutex(Capture())
    private let menu: RadialMenuSession<ID>
    private let mapping: @Sendable (PhysicalEvent) -> RadialMenuSession<ID>.Input?

    public init(_ menu: RadialMenuSession<ID>, mapping: @escaping @Sendable (PhysicalEvent) -> RadialMenuSession<ID>.Input? = RadialMenuInput<ID>.standard) {
        (self.menu, self.mapping) = (menu, mapping)
    }

    public static func standard(_ input: PhysicalEvent) -> RadialMenuSession<ID>.Input? {
        let delta = input.trigger == .wheel(.vertical) ? input.delta.y : input.delta.x
        return switch (input.trigger, input.edge) {
        case (.keyCode(let code), .down): keys[code]
        case (.button(.right), .down), (.button(.left), .cancel): .cancel
        case (.button(.left), .down), (.button(.left), .up): .button(isPressed: input.edge == .down)
        case (.movement, _): .move(by: CGVector(dx: input.delta.x, dy: input.delta.y))
        case (.wheel, .up), (.wheel, .cancel): .scroll(by: 0)
        case (.wheel, let edge): delta.isFinite && delta != 0 ? .scroll(by: delta > 0 ? 1 : -1, isContinuing: edge != .pulse) : nil
        case (_, _): nil
        }
    }

    private static var keys: [CGKeyCode: RadialMenuSession<ID>.Input] {
        let actions: [Key.Special: RadialMenuSession<ID>.Input] = [
            .escape: .cancel, .left: .step(-1), .up: .step(-1), .right: .step(1), .down: .step(1), .return: .confirm, .enter: .confirm, .space: .confirm
        ]
        return Dictionary(actions.map { key, action in (key.codes.key, action) }) { first, _ in first }
    }

    public func begin(trigger: Trigger?, device: UUID?) {
        capture.withLock { state in
            state.generation &+= 1
            state.source = (trigger, device)
        }
    }
    public func end() { capture.withLock { $0.source = nil } }

    public func intercept(_ input: PhysicalEvent) -> Bool {
        let opening = capture.withLock { $0.source == nil ? nil : $0.generation }
        let mapped = opening.flatMap { _ in mapping(input) }
        return capture.withLock { state in
            let result = state.receive(input, during: opening, mapped: mapped)
            switch result.event {
            case let event?:
                menu.send(event)
                return true
            case nil: return result.consumed
            }
        }
    }
}
