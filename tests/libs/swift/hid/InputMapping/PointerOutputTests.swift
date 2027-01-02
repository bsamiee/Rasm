internal import CoreHID
internal import CustomDump
internal import Foundation
internal import Pointer
internal import Testing

@testable internal import InputMapping

// --- [TESTS] ---------------------------------------------------------------------------

struct MouseKeyTests {
    private static let interval = Duration.milliseconds(20)

    private static func tuning(scale: Double = 1, invertsWheel: Bool = false) -> KeyboardRemapper.MouseKey.Motion.Tuning { .init(interval: interval, scale: scale, invertsWheel: invertsWheel) }

    @Test func mouseKeysAccumulateSubpixelMotionAndKeepSharedButtonsDown() {
        let (first, second) = (UUID(), UUID())
        let drag = KeyboardRemapper.MouseKey(buttons: [.left], movement: [0.5, 0])
        let hold = KeyboardRemapper.MouseKey(buttons: [.left])
        var motion = KeyboardRemapper.MouseKey.Motion()
        #expect(motion.apply(drag, from: nil, press: first, edge: .down, at: .zero, tuning: Self.tuning()) == [.init(buttons: [1])])
        #expect(motion.apply(hold, from: nil, press: second, edge: .down, at: .zero, tuning: Self.tuning()).isEmpty)
        #expect(motion.advance(at: Self.interval, tuning: Self.tuning()) == [.init(buttons: [1], values: [.genericDesktop(.x): 1])])
        #expect(motion.apply(drag, from: nil, press: first, edge: .cancel, at: Self.interval, tuning: Self.tuning()).isEmpty)
        #expect(motion.deadline == nil)
        #expect(motion.apply(hold, from: nil, press: second, edge: .up, at: Self.interval, tuning: Self.tuning()) == [.init()])
    }

    @Test func equalKeysOfOneDeviceMoveOnceAndSpeedsMultiply() {
        let device = UUID()
        let move = KeyboardRemapper.MouseKey(movement: [4, 0])
        var motion = KeyboardRemapper.MouseKey.Motion()
        #expect(motion.apply(move, from: device, press: UUID(), edge: .down, at: .zero, tuning: Self.tuning()) == [.init(values: [.genericDesktop(.x): 4])])
        #expect(motion.apply(move, from: device, press: UUID(), edge: .down, at: .zero, tuning: Self.tuning()) == [.init(values: [.genericDesktop(.x): 4])])
        let faster = motion.apply(.init(movement: [1, 0], speed: 2), from: device, press: UUID(), edge: .down, at: .zero, tuning: Self.tuning(scale: 2))
        #expect(faster == [.init(values: [.genericDesktop(.x): 20])])
    }

    @Test func theWheelTurnsOverWithoutNaturalScrolling() {
        var motion = KeyboardRemapper.MouseKey.Motion()
        let reports = motion.apply(.init(wheel: [0, 1]), from: nil, press: UUID(), edge: .down, at: .zero, tuning: Self.tuning(invertsWheel: true))
        #expect(reports == [.init(values: [.genericDesktop(.wheel): -1])])
    }

    @Test func aTransformSwapsThenFlipsThenDiscards() {
        let pointer = KeyboardRemapper.MotionTransform(swapping: [.xy], flipping: [.y])
        let wheels = KeyboardRemapper.MotionTransform(swapping: [.wheels], discarding: [.x])
        #expect(pointer(input(.movement, .change, at: 0, delta: [3, 5]))?.delta == [5, -3])
        #expect(wheels(input(.wheel(.vertical), .change, at: 0, delta: [1, -2]))?.delta == [2, -1])
        #expect(wheels(input(.movement, .change, at: 0, delta: [3, 0])) == nil)
    }
}

struct MotionScrollTests {
    private static let interval = Duration.milliseconds(20)

    @Test func motionBecomesOneWheelStepWhenItsWindowCloses() {
        var counter = KeyboardRemapper.MotionScroll.Counter(.init(momentum: false))
        #expect(counter.receive([0, 10], at: .zero, interval: Self.interval) == .zero)
        #expect(counter.advance(at: .milliseconds(120), interval: Self.interval) == [0, -1])
        #expect(counter.advance(at: .milliseconds(140), interval: Self.interval) == .zero)
        #expect(counter.deadline == nil)
    }

    @Test func momentumSpreadsALongStrokeOverLaterTicks() {
        var counter = KeyboardRemapper.MotionScroll.Counter(.init())
        _ = counter.receive([0, 1000], at: .zero, interval: Self.interval)
        let steps = [120, 140, 160].map { counter.advance(at: .milliseconds($0), interval: Self.interval) }
        expectNoDifference(steps, [[0, -1], .zero, [0, -1]])
    }
}

struct StickMotionTests {
    private static func travel(_ motion: inout KeyboardRemapper.StickMotion.Motion, _ value: Double, at milliseconds: Int) -> SIMD2<Double>? {
        motion.receive(value, from: .movement, at: 0, time: .milliseconds(milliseconds), in: .init())?.1
    }

    @Test func aStickMovesByTheChangeOfItsTiltOutsideTheDeadZone() throws {
        var motion = KeyboardRemapper.StickMotion.Motion(.init())
        #expect(Self.travel(&motion, 0.05, at: 0) == nil)
        let moved = try #require(Self.travel(&motion, 0.5, at: 10))
        #expect(abs(moved.x - 7.2) < 1e-9 && moved.y == 0)
    }

    @Test func aStickHeldAtItsEdgeKeepsMovingAfterTheDelay() {
        var motion = KeyboardRemapper.StickMotion.Motion(.init())
        #expect(Self.travel(&motion, 1, at: 0) == nil)
        #expect(motion.advance(at: .milliseconds(299), in: .init())?.1 == nil)
        #expect(motion.advance(at: .milliseconds(300), in: .init())?.1 == [8, 0])
        #expect(motion.deadline == .milliseconds(320))
    }

    @Test func aFormulaReplacesTheStandingSpeed() throws {
        var motion = try KeyboardRemapper.StickMotion.Motion(.init(formulas: [.x: RuleExpression("delta_magnitude * 2")]))
        #expect(Self.travel(&motion, 0.5, at: 0) == [1, 0])
    }

    @Test func aGainOfItsOwnScalesTheTravelOfATilt() {
        var motion = KeyboardRemapper.StickMotion.Motion(.init(movement: .init(gain: .init(delta: 2))))
        #expect(Self.travel(&motion, 0.5, at: 0) == [1, 0])
    }

    @Test func swappedSticksTradeTheCursorForTheWheel() {
        var motion = KeyboardRemapper.StickMotion.Motion(.init(isSwapped: true))
        let moved = motion.receive(0.5, from: .movement, at: 1, time: .zero, in: .init())
        #expect(moved?.0 == .wheel(.vertical))
        #expect(moved?.1.y == 0.5)
    }
}
