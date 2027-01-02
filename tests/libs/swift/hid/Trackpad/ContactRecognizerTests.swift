internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private func frame(_ fingers: Int, at milliseconds: Int, force: Double? = nil, x: Double = 0.3) -> MultitouchDevice.Frame {
    let contacts = (0..<fingers).map { index in MultitouchContact(pathID: Int32(index), fingerID: Int32(index), state: .touching, position: CGPoint(x: x + 0.1 * Double(index), y: 0.5), force: force) }
    return .init(deviceID: 1, contacts: contacts, timestamp: .milliseconds(milliseconds), number: UInt64(milliseconds))
}

extension ContactRecognizer {
    fileprivate mutating func receive(_ fingers: Int, at milliseconds: Int, isResting: Bool = true, force: Double? = nil) -> [Event] {
        receive(frame(fingers, at: milliseconds, force: force), at: .milliseconds(milliseconds), isResting: isResting, gesture: nil)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ContactRecognizerTests {
    @Test(arguments: [(150, true), (250, false)]) func aTapLiftsWithinItsDuration(lift: Int, isTap: Bool) {
        var recognizer = ContactRecognizer(tapDuration: .milliseconds(200))
        expectNoDifference(recognizer.receive(1, at: 0), [.init(.rest, fingers: 1, .began)])
        expectNoDifference(recognizer.receive(2, at: 20), [.init(.rest, fingers: 1, .ended), .init(.rest, fingers: 2, .began)])
        let events = recognizer.receive(0, at: lift)
        expectNoDifference(events.filter { event in event.kind == .tap }, isTap ? [.init(.tap, fingers: 2)] : [])
        expectNoDifference(events.last, .init(.rest, fingers: 2, .ended))
    }

    @Test func aClickOrMovementEndsATap() {
        let taps = [true, false].map { clicks in
            var recognizer = ContactRecognizer(tapDuration: .milliseconds(200))
            _ = recognizer.receive(1, at: 0)
            let fingers = clicks ? recognizer.click() : nil
            _ = recognizer.receive(1, at: 20, isResting: clicks)
            return (fingers, recognizer.receive(0, at: 40).contains { event in event.kind == .tap })
        }
        expectNoDifference(taps.map(\.0), [1, nil])
        expectNoDifference(taps.map(\.1), [false, false])
    }

    @Test func aForcePressLastsUntilItsStageFalls() {
        var recognizer = ContactRecognizer(tapDuration: .milliseconds(200))
        _ = recognizer.receive(2, at: 0, force: 50)
        _ = recognizer.receive(2, at: 10, force: 60)
        expectNoDifference(recognizer.force(at: .milliseconds(15)), 120)
        expectNoDifference(recognizer.force(at: .milliseconds(25)), nil)
        let phases = [1, 2, 2, 1, 0].map { stage in recognizer.press(to: stage)?.phase }
        expectNoDifference(phases, [nil, .began, nil, .ended, nil])
        expectNoDifference(recognizer.stage, 0)
    }

    @Test func aLiftedHandEndsThePressItHeld() {
        var recognizer = ContactRecognizer(tapDuration: .milliseconds(200))
        _ = recognizer.receive(1, at: 0)
        _ = recognizer.press(to: 1)
        expectNoDifference(recognizer.press(to: 2), .init(.force, fingers: 1, .began))
        expectNoDifference(recognizer.receive(0, at: 300).first, .init(.force, fingers: 1, .ended))
    }

    @Test func aGestureReportsTheStepsOfItsMovementUnderItsOpening() throws {
        var (touches, recognizer) = (TouchRecognizer(deviceID: 1, configuration: .init()), ContactRecognizer(tapDuration: .zero))
        let frames = [(0.3, 0), (0.4, 20), (0.45, 40)].map { x, time in frame(3, at: time, x: x) } + [frame(0, at: 60)]
        let events = frames.flatMap { frame in
            _ = touches.process(frame)
            return recognizer.receive(frame, at: frame.timestamp, isResting: false, gesture: touches.observedEvent)
        }
        expectNoDifference(events.map(\.phase), [.began, .changed, .ended])
        expectNoDifference(events.map { event in (event.displacement.x * 100).rounded() }, [10, 5, 0])
        expectNoDifference(recognizer.activeGesture, nil)
    }

    // --- [TRAVEL]

    @Test func aSurfaceMeasuresTravelInMillimeters() throws {
        let surface = try #require(MultitouchDevice.Surface(millimeters: SIMD2(160, 100)))
        expectNoDifference(surface.millimeters(for: CGVector(dx: 0.25, dy: 0.5)), SIMD2(40, 50))
        expectNoDifference([SIMD2(0, 100), SIMD2(160, .nan)].map(MultitouchDevice.Surface.init(millimeters:)), [nil, nil])
    }

    @Test func travelWithoutASurfaceCountsNothing() throws {
        let surfaces: [MultitouchDevice.Surface?] = [MultitouchDevice.Surface(millimeters: SIMD2(100, 100)), nil]
        let speeds = try surfaces.map { surface in
            var measurement = try PointerMeasurement(capacity: 4)
            measurement.receive(frame(1, at: 10, x: 0.4), after: frame(1, at: 0, x: 0.3), on: surface)
            return try measurement.reading(at: .seconds(1)).speeds.maximum.map { speed in speed.rounded() }
        }
        expectNoDifference(speeds, [100, nil])
    }

    // --- [PRESSURE]

    @Test func aPressKeepsTheForcesOfBothStagesByLevel() {
        var measurement = PressMeasurement(capacity: 4)
        measurement.press(60, at: .light, stage: 1)
        measurement.press(140, at: .light, second: .medium, stage: 2)
        measurement.press(60, at: .firm, stage: 1)
        measurement.press(50, at: .firm, stage: 2)
        measurement.click(70, at: .light)
        measurement.click(nil, at: .firm)
        measurement.receive(frame(2, at: 0, force: 30))
        let reading = measurement.reading
        expectNoDifference(reading.first, [.light: 60])
        expectNoDifference(reading.second, [.medium: 140])
        expectNoDifference(reading.clicks, [.light: 70])
        expectNoDifference(reading.pressures.maximum, 60)
    }
}
