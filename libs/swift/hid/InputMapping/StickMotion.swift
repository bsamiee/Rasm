public import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

extension KeyboardRemapper {
    @DefaultedCodable @MemberwiseInit(.public) public struct StickMotion: Hashable, Sendable {
        public enum Formula: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
            case x
            case y
            case horizontalWheel
            case verticalWheel
        }

        public enum Variable: String, CaseIterable, Sendable {
            case radian
            case deltaMagnitude = "delta_magnitude"
            case absoluteMagnitude = "absolute_magnitude"
            case continuedMovement = "continued_movement"
        }

        @DefaultedCodable @MemberwiseInit(.public) public struct Gain: Hashable, Sendable {
            @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Band: Codable, Hashable, Sendable {
                public var below: Double?
                public var gain: Double
            }

            public static let movement = Self(delta: 16, held: [Band(below: 1.5, gain: 8), Band(below: 2, gain: 12), Band(gain: 24)])
            public static let wheels = Self(delta: 1, held: [Band(gain: 0.1)])

            public var delta: Double = 1
            public var held: [Band] = []

            func travel(of tilt: Tilt) -> Double { tilt.isContinued ? tilt.magnitude * (held.first { band in band.below.map { tilt.magnitude < $0 } ?? true }?.gain ?? 0) : tilt.delta * delta }
        }

        @DefaultedCodable @MemberwiseInit(.public) public struct Stick: Hashable, Sendable {
            public var deadZone: Double = 0.1
            public var deltaThreshold: Double = 0.02
            public var continuedThreshold: Double = 1
            @Init @Seconds public var interval: Duration = .milliseconds(20)
            public var gain: Gain = .movement
        }

        public var isSwapped: Bool = false
        public var movement: Stick = .init()
        public var wheels: Stick = .init(interval: .milliseconds(10), gain: .wheels)
        @Init @Seconds public var continuationDelay: Duration = .milliseconds(300)
        public var formulas: [Formula: RuleExpression] = [:]
    }
}

extension KeyboardRemapper.StickMotion {
    enum Role: Int, CaseIterable, Sendable {
        case movement
        case wheels

        var opposite: Self {
            switch self {
            case .movement: .wheels
            case .wheels: .movement
            }
        }

        func trigger(for delta: SIMD2<Double>) -> Trigger {
            switch self {
            case .movement: .movement
            case .wheels: .wheel(ScrollAxis(dominantIn: delta))
            }
        }

        var formulas: (horizontal: Formula, vertical: Formula) {
            switch self {
            case .movement: (.x, .y)
            case .wheels: (.horizontalWheel, .verticalWheel)
            }
        }
    }

    struct Tilt: Sendable {
        let radian: Double
        let magnitude: Double
        let delta: Double
        var isContinued = false

        var direction: SIMD2<Double> { [cos(radian), sin(radian)] }
        var bindings: [String: Double] {
            [Variable.radian.rawValue: radian, Variable.deltaMagnitude.rawValue: delta, Variable.absoluteMagnitude.rawValue: magnitude, Variable.continuedMovement.rawValue: isContinued ? 1 : 0]
        }

        func travel(as role: Role, gain: Gain) -> SIMD2<Double> {
            let full = direction * gain.travel(of: self)
            let (x, y) = (abs(direction.x), abs(direction.y))
            return switch role {
            case .movement: full
            case .wheels: [x > y ? full.x : 0, x < y ? full.y : 0]
            }
        }
    }

    private struct Sensor: Sendable {
        var level = SIMD2<Double>.zero
        private var previous = 0.0
        private(set) var tilt = Tilt(radian: 0, magnitude: 0, delta: 0)

        func isContinued(_ settings: Stick) -> Bool { tilt.magnitude >= settings.continuedThreshold }

        mutating func update(_ value: Double, at component: Int, settings: Stick) {
            level[component] = value
            let magnitude = min(1, hypot(level.x, level.y))
            let change = max(0, magnitude - previous)
            let isMinor = magnitude < settings.continuedThreshold && change > 0 && change < settings.deltaThreshold
            let isResting = magnitude <= settings.deadZone
            previous = isMinor ? previous : magnitude
            tilt = Tilt(radian: atan2(level.y, level.x), magnitude: isResting ? 0 : magnitude, delta: isMinor || isResting ? 0 : change)
        }
    }

    struct Motion: Sendable {
        private var settings: KeyboardRemapper.StickMotion
        private var sensors = [Sensor(), Sensor()]
        private var continued: (role: Role, deadline: Duration)?

        init(_ settings: KeyboardRemapper.StickMotion) { self.settings = settings }

        var deadline: Duration? { continued?.deadline }

        private func options(of role: Role) -> Stick { role == .movement ? settings.movement : settings.wheels }

        func applying(_ settings: KeyboardRemapper.StickMotion) -> Self {
            var next = self
            next.settings = settings
            return next
        }

        mutating func receive(_ value: Double, from stick: Role, at component: Int, time: Duration, in context: RuleContext) -> (trigger: Trigger, delta: SIMD2<Double>)? {
            let role = settings.isSwapped ? stick.opposite : stick
            sensors[role.rawValue].update(value, at: component, settings: options(of: role))
            switch continued {
            case nil where sensors[role.rawValue].isContinued(options(of: role)):
                continued = (role, time.deadline(after: settings.continuationDelay))
                return nil
            case nil: return sample(role, in: context)
            case .some:
                let holds = Role.allCases.contains { sensors[$0.rawValue].isContinued(options(of: $0)) }
                continued = holds ? continued : nil
                return nil
            }
        }

        mutating func advance(at now: Duration, in context: RuleContext) -> (trigger: Trigger, delta: SIMD2<Double>)? {
            switch continued {
            case (let role, let due)? where due <= now:
                let interval = max(options(of: role).interval, .milliseconds(1))
                let missed = ((now - due) / interval).rounded(.down) + 1
                continued = (role, due.deadline(after: interval * missed))
                return sample(role, in: context)
            case .some, nil: return nil
            }
        }

        private func sample(_ role: Role, in context: RuleContext) -> (trigger: Trigger, delta: SIMD2<Double>)? {
            let tilt = self.tilt(of: role)
            let native = tilt.travel(as: role, gain: options(of: role).gain)
            let (horizontal, vertical) = role.formulas
            let bindings = settings.formulas.isEmpty ? [:] : tilt.bindings
            func travel(_ formula: Formula, fallback: Double) -> Double { settings.formulas[formula].map { $0.evaluate(in: context, binding: bindings) ?? 0 } ?? fallback }
            let delta = SIMD2(travel(horizontal, fallback: native.x), travel(vertical, fallback: native.y))
            return delta == .zero || !delta.x.isFinite || !delta.y.isFinite ? nil : (role.trigger(for: delta), delta)
        }

        private func tilt(of role: Role) -> Tilt {
            let (tilt, other) = (sensors[role.rawValue].tilt, sensors[role.opposite.rawValue].tilt.magnitude)
            let holds = continued?.role == role
            let extra = holds && sensors[role.rawValue].isContinued(options(of: role)) ? other : 0
            return Tilt(radian: tilt.radian, magnitude: tilt.magnitude + extra, delta: tilt.delta + extra, isContinued: holds)
        }
    }
}
