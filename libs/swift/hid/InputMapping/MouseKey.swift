internal import Algorithms
internal import CoreHID
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

extension KeyboardRemapper {
    @MemberwiseInit(.public) public struct MouseKey: Hashable, Codable, Sendable {
        public var buttons: Set<MouseButton> = []
        public var movement: SIMD2<Double> = .zero
        public var wheel: SIMD2<Double> = .zero
        public var speed: Double = 1

        var isMoving: Bool { movement != .zero || wheel != .zero }
        var button: MouseButton? { !isMoving && buttons.count == 1 ? buttons.first : nil }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct MotionTransform: Hashable, Sendable {
        public var movement: PointerAxes = .init()
        public var wheel: PointerAxes = .init()

        func callAsFunction(_ event: PhysicalEvent) -> PhysicalEvent? {
            var moved = event
            switch event.trigger {
            case .movement: moved.delta = movement(event.delta)
            case .wheel:
                moved.delta = wheel(event.delta)
                moved.trigger = .wheel(ScrollAxis(dominantIn: moved.delta))
            case .key, .keyCode, .anyKey, .anyUsage, .button, .anyButton, .control, .anyWheel, .gesture, .axis, .application, .device, .chord, .sequence, .stroke: return event
            }
            return moved.delta == .zero ? nil : moved
        }
    }
}

extension KeyboardRemapper.MouseKey {
    struct Motion: Sendable {
        struct Tuning: Sendable {
            let interval: Duration
            let scale: Double
            let invertsWheel: Bool
        }

        private struct Action: Hashable, Sendable {
            let device: UUID?
            let key: KeyboardRemapper.MouseKey
        }

        private struct Remainder: Sendable {
            private var counts = SIMD4<Double>.zero

            mutating func take(_ delta: SIMD4<Double>) -> [HIDUsage: Int32] {
                let value = counts + delta
                let steps = value.rounded(.towardZero)
                counts = value - steps
                return Dictionary(
                    uniqueKeysWithValues: Motion.axes.enumerated().compactMap { index, usage -> (HIDUsage, Int32)? in
                        Int(exactly: steps[index]).flatMap { $0 == 0 ? nil : (usage, Int32(clamping: $0)) }
                    })
            }
        }

        private static let axes: [HIDUsage] = [.genericDesktop(.x), .genericDesktop(.y), .consumer(.acPan), .genericDesktop(.wheel)]
        private var held: OrderedDictionary<UUID, Action> = [:]
        private var physical: [PhysicalEvent.Source: MouseButton] = [:]
        private var passed = Remainder()
        private var generated = Remainder()
        private(set) var deadline: Duration?

        private var buttons: Set<Int> { Set(chain(held.values.lazy.flatMap(\.key.buttons), physical.values).map(\.usage)) }
        private func report(_ values: [HIDUsage: Int32] = [:]) -> VirtualPointer.Report { .init(buttons: buttons, values: values) }
        private func changes(since old: Set<Int>) -> [VirtualPointer.Report] { buttons == old ? [] : [report()] }

        private func velocity(_ tuning: Tuning) -> SIMD4<Double> {
            let actions: [KeyboardRemapper.MouseKey] = held.values.uniqued().map(\.key)
            let speed: Double = actions.reduce(1) { product, key in product * key.speed }
            let movement: SIMD2<Double> = actions.reduce(.zero) { total, key in total + key.movement }
            let wheel: SIMD2<Double> = actions.reduce(.zero) { total, key in total + key.wheel }
            let turn: Double = tuning.invertsWheel ? -1 : 1
            return SIMD4(lowHalf: movement * tuning.scale, highHalf: wheel * turn) * speed
        }

        // --- [PHYSICAL]

        mutating func detach(_ device: UUID?) -> [VirtualPointer.Report] {
            let old = buttons
            physical = physical.filter { device != nil && $0.key.device != device }
            return changes(since: old)
        }

        mutating func deliver(_ event: PhysicalEvent, route: PhysicalEvent.Route) -> [VirtualPointer.Report] {
            let old = buttons
            let source = PhysicalEvent.Source(event)
            let passes = route == .pass || route == .replay
            switch (event.trigger, event.edge) {
            case (.button(let button), .down) where passes: physical[source] = button
            case (.button(let button), .up) where route == .replay && physical[source] == nil: return [.init(buttons: old.union([button.usage])), .init(buttons: old)]
            case (.button, .up), (.button, .cancel): physical[source] = nil
            case (.movement, .change) where passes, (.wheel, .change) where passes: return move(event)
            default: return []
            }
            return changes(since: old)
        }

        mutating func move(_ event: PhysicalEvent) -> [VirtualPointer.Report] {
            let values = passed.take(event.trigger == .movement ? [event.delta.x, event.delta.y, 0, 0] : [0, 0, event.delta.x, -event.delta.y])
            return values.isEmpty ? [] : [report(values)]
        }

        mutating func scroll(_ wheel: SIMD2<Double>) -> [VirtualPointer.Report] {
            let values = passed.take([0, 0, wheel.x, wheel.y])
            return values.isEmpty ? [] : [report(values)]
        }

        // --- [KEYS]

        mutating func apply(_ key: KeyboardRemapper.MouseKey, from device: UUID?, press: UUID, edge: PhysicalEvent.Edge, at time: Duration, tuning: Tuning) -> [VirtualPointer.Report] {
            let (old, previous) = (buttons, velocity(tuning))
            switch edge {
            case .up, .cancel: held[press] = nil
            case .down, .pulse, .change: held[press] = Action(device: device, key: key)
            }
            let pressed = changes(since: old)
            let moved = key.isMoving ? restart(from: previous, at: time, tuning: tuning) : []
            let steps = moved.isEmpty ? pressed : moved
            return edge == .pulse || edge == .change ? steps + apply(key, from: device, press: press, edge: .up, at: time, tuning: tuning) : steps
        }

        private mutating func restart(from previous: SIMD4<Double>, at time: Duration, tuning: Tuning) -> [VirtualPointer.Report] {
            let current = velocity(tuning)
            generated = current == previous ? generated : Remainder()
            deadline = current == .zero || tuning.interval <= .zero ? nil : time.deadline(after: tuning.interval)
            let values = generated.take(current)
            return values.isEmpty ? [] : [report(values)]
        }

        mutating func advance(at time: Duration, tuning: Tuning) -> [VirtualPointer.Report] {
            switch deadline {
            case let due? where due <= time && tuning.interval > .zero:
                let elapsed = ((time - due) / tuning.interval).rounded(.down) + 1
                deadline = due.deadline(after: tuning.interval * elapsed)
                let values = generated.take(velocity(tuning) * elapsed)
                return values.isEmpty ? [] : [report(values)]
            case .some, nil: return []
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MouseButton { var usage: Int { rawValue + 1 } }
