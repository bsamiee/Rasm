internal import Clocks
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct EmissionTests {
    @Test func aParticleLeavesItsOriginClearAndEndsWithinItsDistance() async {
        await propertyCheck(
            input: Gen.int(in: 0...10), Gen.int(in: 1...4_000),
            perform: { index, burst in
                let emission = Emission.spray
                let particle = emission.particles(of: burst)[index]
                let (start, end) = (particle.pose(at: 0), particle.pose(at: 1))
                expectNoDifference(start.offset, .zero)
                expectNoDifference([start.opacity, end.opacity], [0, 0])
                #expect((39.999...90.001).contains(hypot(end.offset.width, end.offset.height)))
                #expect(emission.scale.contains(particle.scale))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func noTwoParticlesOfABurstShareAWay() {
        let places = Emission.spray.particles(of: 7).map { particle in particle.pose(at: 1).offset.width }
        expectNoDifference(Set(places).count, 11)
    }

    @Test func burstsKeepTheirNewestLimitAndRetireAtDeadline() {
        let start = AnyClock(TestClock()).now
        var bursts = Bursts()
        [0, 0.5, 1].forEach { delay in bursts.launch(at: start.advanced(by: .seconds(delay)), lasting: 1, particles: Emission.spray.particles(of:)) }
        bursts.keep(2)
        expectNoDifference(bursts.flying.map(\.id), [2, 3])
        expectNoDifference(bursts.deadline, start.advanced(by: .seconds(1.5)))
        bursts.retire(at: start.advanced(by: .seconds(1.5)))
        expectNoDifference(bursts.flying.map(\.id), [3])
        bursts.retire(at: start.advanced(by: .seconds(2)))
        expectNoDifference(bursts.deadline, nil)
    }
}
