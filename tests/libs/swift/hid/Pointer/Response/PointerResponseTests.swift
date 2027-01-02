internal import CustomDump
internal import IOKit
internal import IOKit.hid
internal import IOKit.hidsystem
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private func snapshot(_ subject: PointerFilter.Subject, index: Double, _ values: [String: Int64] = [:]) -> PointerFilter.Snapshot {
    let type = subject == .tracking ? kIOHIDPointerAccelerationTypeKey : kIOHIDScrollAccelerationTypeKey
    let key = subject == .tracking ? kIOHIDMouseAccelerationTypeKey : kIOHIDMouseScrollAccelerationKey
    let fields: [(PointerFilter.Address, PointerFilter.Observation)] = [(.service(type), .value(.string(key))), (.service(key), .value(.integer(Int64(index * 65_536))))]
    let extra = values.map { key, word in (PointerFilter.Address.service(key), PointerFilter.Observation.value(.integer(word))) }
    return PointerFilter.Snapshot(serviceID: 7, subject: subject, observations: Dictionary(uniqueKeysWithValues: fields + extra))
}

private func response(_ destination: PointerFilter.Destination = .mouse) throws -> PointerResponse {
    var response = try PointerResponse(destination, pointsPerLine: 10)
    [PointerFilter.Subject.tracking, .scrolling].forEach { subject in
        let snapshot = snapshot(subject, index: 0.6875)
        response[subject] = .init(original: snapshot, live: snapshot, replaced: nil)
    }
    return response
}

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerResponseTests {
    @Test func nothingStatedChangesNothing() throws {
        expectNoDifference(try response().change(for: .tracking, .init()), nil)
        expectNoDifference(try response().change(for: .scrolling, .init(isAccelerated: false)), nil)
    }

    @Test func aSystemSpeedClearsTheCurvesOfItsDestination() throws {
        expectNoDifference(try response().change(for: .tracking, .init(path: .system, speed: 1.5)), .init(destination: .shared, index: 1.5, curves: .empty))
        expectNoDifference(try response().change(for: .scrolling, .init(path: .system)), .init(destination: .mouse, index: 0.6875, curves: .empty))
        expectNoDifference(try response(.trackpad).change(for: .scrolling, .init(speed: 1))?.destination, .trackpad)
    }

    @Test func motionWithoutAccelerationTakesOneGainAtEverySpeed() throws {
        let change = try #require(try response().change(for: .tracking, .init(isAccelerated: false)))
        switch change.curves {
        case .uniform(let parameters): expectNoDifference([parameters[.parabolic], parameters[.cubic], parameters[.quartic]], [0, 0, 0])
        case .interpolated, nil: Issue.record("Motion without acceleration wrote \(String(describing: change.curves))")
        }
    }

    @Test func anIndexIsFoundAgainFromWhatItDelivers() throws {
        var response = try response()
        (response.resolution, response.pointsPerMillimeter, response.backingScale) = (1_000, 4, 2)
        let gain = try response.model(of: .system(index: 0.5), for: .tracking).value(at: 10)
        #expect(abs(try response.index(delivering: gain, at: 10, for: .tracking, current: 0.25) - 0.5) < 0.01)
        expectNoDifference(try response.hasContinuousIndex(for: .tracking), true)
        expectNoDifference(try response.hasContinuousIndex(for: .scrolling), false)
    }

    @Test func aPostedCurveAnswersByItsStepsAndAFilteredOneByItsNotches() throws {
        let (response, curve) = (try response(), try ParametricCurve(linear: 2))
        let steps = try WheelSubdivision(stepsPerTurn: 1, countsPerTurn: 1, delivery: .wholeSteps)
        expectNoDifference(try response.model(of: .curve(curve, isPosted: true), for: .scrolling, along: .horizontal), .steps(curve, reference: steps.referenceSpeed))
        let posted = try response.model(of: .curve(curve, isPosted: true), for: .scrolling, along: .horizontal)
        expectNoDifference(try posted.value(at: 5), 2)
        expectNoDifference(try posted.breaks(through: 100), [])
    }

    @Test func aTrackpadCurveIsWrittenWhole() throws {
        let parameters = try ParametricCurve(linear: 1, parabolic: 0.5)
        let change = try response(.trackpad).change(for: .tracking, .init(path: .custom, parameters: parameters))
        expectNoDifference(change, .init(destination: .trackpad, index: 0.6875, curves: .uniform(try parameters.encoded())))
    }

    @Test func aRequestReadsTheSnapshotItIsGiven() throws {
        let request = try response().request(for: .tracking, .init(path: .system))
        expectNoDifference(try request(snapshot(.tracking, index: 2))?.index, 2)
    }

    @Test(arguments: [
        (ResponseSettings(path: .custom, usesFineSteps: true), true), (.init(path: .custom, duration: .milliseconds(100)), true), (.init(path: .custom, duration: .zero), false),
        (.init(path: .system, usesFineSteps: true), false)
    ]) func onlyACustomPathWithFineStepsOrADurationIsPosted(settings: ResponseSettings, isPosted: Bool) { expectNoDifference(settings.requiresPosting, isPosted) }

    @Test func settingsTakeFromTheirBaseWhatTheyLeaveOpen() {
        let base = ResponseSettings(path: .system, speed: 1, direction: .natural)
        expectNoDifference(ResponseSettings(speed: 2).merging(base), .init(path: .system, speed: 2, direction: .natural))
    }

    @Test func aWheelWithoutAProtocolCountsItsNotchesWhole() throws {
        let steps = try #require(try response().subdivision(along: .vertical, usesFineSteps: false))
        expectNoDifference([steps.stepsPerTurn, steps.countsPerTurn], [1, 1])
        expectNoDifference(try response().subdivision(along: .vertical, usesFineSteps: true), nil)
    }
}
