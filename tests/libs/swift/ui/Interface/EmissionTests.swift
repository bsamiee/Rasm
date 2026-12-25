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
                let (start, end) = (emission.particle(index, of: burst, at: 0), emission.particle(index, of: burst, at: 1))
                expectNoDifference(start.offset, .zero)
                expectNoDifference([start.opacity, end.opacity], [0, 0])
                #expect((39.999...90.001).contains(hypot(end.offset.width, end.offset.height)))
                #expect(emission.scale.contains(end.scale))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func noTwoParticlesOfABurstShareAWay() {
        let places = (0..<11).map { index in Emission.spray.particle(index, of: 7, at: 1).offset.width }
        expectNoDifference(Set(places).count, 11)
    }

    @Test func aParticleTakesTheSameWayInEveryFrame() {
        let (first, second) = (Emission.spray.particle(3, of: 2, at: 0.4), Emission.spray.particle(3, of: 2, at: 0.4))
        expectNoDifference(first.offset, second.offset)
        expectNoDifference(first.turn, second.turn)
    }
}
