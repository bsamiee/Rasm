public import Encoding
internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension KeyboardRemapper {
    @DefaultedCodable @MemberwiseInit(.public) public struct MotionScroll: Hashable, Sendable {
        public var momentum: Bool = true
        public var speed: Double = 1
        public var threshold: Int = 128
        @Init @Seconds public var recentDuration: Duration = .milliseconds(100)
        public var directionLock: Int = 4
        @Init @Seconds public var interval: Duration = .milliseconds(100)
    }
}

extension KeyboardRemapper.MotionScroll {
    struct Counter: Sendable {
        private enum Axis: Int, Sendable {
            case horizontal
            case vertical

            init(_ extent: SIMD2<Int>) { self = extent.x > extent.y ? .horizontal : .vertical }
        }

        private static let longestPause = 10
        private static let steepestRatio = 10.0

        private let options: KeyboardRemapper.MotionScroll
        private var entries: [(counts: SIMD2<Int>, time: Duration)] = []
        private var chunks: [(travel: SIMD2<Int>, time: Duration)] = []
        private var axis: Axis?
        private var total = 0
        private var carried = 0
        private var decay = 0
        private var pulses = 0
        private var pause = 0
        private var lastScroll: Duration?
        private(set) var deadline: Duration?

        init(_ options: KeyboardRemapper.MotionScroll) { self.options = options }

        private var unit: Int { max(options.threshold, 1) }

        mutating func receive(_ delta: SIMD2<Double>, at time: Duration, interval: Duration) -> SIMD2<Double> {
            entries.append((SIMD2(Int(exactly: delta.x.rounded()) ?? 0, Int(exactly: delta.y.rounded()) ?? 0), time))
            return advance(at: time, interval: interval)
        }

        mutating func advance(at now: Duration, interval: Duration) -> SIMD2<Double> {
            let isGathering = gather(at: now)
            let scrolled = scroll(at: now)
            deadline = isGathering || scrolled.continues ? now.deadline(after: interval) : nil
            return scrolled.wheel
        }

        // --- [TRAVEL]

        private static func net(_ values: [Int]) -> Int {
            let (backward, forward) = (values.filter { $0 < 0 }.reduce(0, +), values.filter { $0 > 0 }.reduce(0, +))
            let isForward = forward == -backward ? values.last { $0 != 0 }.map { $0 > 0 } == true : forward > -backward
            return isForward ? forward : backward
        }

        private static func extent(_ travel: some Sequence<SIMD2<Int>>) -> SIMD2<Int> { travel.reduce(into: .zero) { $0 &+= SIMD2(abs($1.x), abs($1.y)) } }

        private mutating func gather(at now: Duration) -> Bool {
            switch entries.first {
            case let first? where now - first.time > options.recentDuration:
                let batch = entries.prefix { $0.time - first.time <= options.recentDuration }.map(\.counts)
                entries.removeFirst(batch.count)
                accumulate(batch, from: first.time)
                return true
            case .some: return true
            case nil: return false
            }
        }

        private mutating func accumulate(_ batch: [SIMD2<Int>], from start: Duration) {
            let lock = options.recentDuration * options.directionLock
            chunks.removeAll { start - $0.time > lock }
            let isFresh = chunks.isEmpty
            let travel = SIMD2(Self.net(batch.map(\.x)), Self.net(batch.map(\.y)))
            chunks.append((travel, start))
            let recent = Self.extent(chunks.lazy.map(\.travel))
            let kept = axis.flatMap { held in !isFresh && (recent.x == recent.y || Axis(recent) == held) ? held : nil }
            let chosen = kept ?? Axis(Self.extent(batch))
            let moved = travel[chosen.rawValue]
            let restarts = kept == nil || moved != 0 && moved.signum() != total.signum()
            axis = chosen
            (carried, decay) = restarts ? (0, options.threshold) : (carried, decay)
            let next = (restarts ? 0 : total) + (Int(exactly: (Double(moved) * options.speed).rounded(.towardZero)) ?? 0)
            total = isFresh || moved != 0 && restarts ? next.signum() * max(abs(next), unit) : next
            restart()
        }

        private mutating func restart() {
            let ratio = min(Double(abs(total)) / Double(unit), Self.steepestRatio)
            switch total {
            case 0: return
            default:
                decay = min(decay, max(1, Int(exactly: (Double(options.threshold) / pow(ratio, 4)).rounded(.towardZero)) ?? .max))
                (lastScroll, pulses, pause) = (nil, 0, 0)
            }
        }

        // --- [SCROLLING]

        private mutating func scroll(at now: Duration) -> (continues: Bool, wheel: SIMD2<Double>) {
            pause -= 1
            switch lastScroll {
            case _ where pause >= 0: return (true, .zero)
            case let last? where now - last > options.interval: return (false, .zero)
            case .some, nil: return step(at: now)
            }
        }

        private mutating func step(at now: Duration) -> (continues: Bool, wheel: SIMD2<Double>) {
            pulses += 1
            let share = options.momentum || pulses == 1 ? Double(total) / Double(pulses) : 0
            carried += Int(share.rounded(.up)) - (share < 0 ? 1 : 0)
            let whole = carried / unit
            let count = options.momentum ? whole.signum() : whole
            carried -= count * unit
            lastScroll = count == 0 ? lastScroll : now
            total -= total.signum() * min(decay, abs(total))
            pause = options.momentum ? min(pulses, Self.longestPause) : 0
            return (total != 0, axis == .horizontal ? [Double(count), 0] : [0, -Double(count)])
        }
    }
}
