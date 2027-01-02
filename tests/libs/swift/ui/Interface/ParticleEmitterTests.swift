internal import Clocks
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ParticleEmitterTests {
    @Test(arguments: [0, 1, 17, 4_000]) func aParticleFollowsTheSamePathAcrossFrames(burst: Int) {
        let particles = ParticleEmitter.spray.particles(of: burst)
        let next = ParticleEmitter.spray.particles(of: burst + 1)
        #expect(next != particles)
        let midpoint = ParticleEmitter.spray.particles(of: burst).map { $0.pose(at: 0.5) }
        expectNoDifference(
            midpoint.map(\.offset),
            particles.map { particle in
                let end = particle.pose(at: 1).offset
                return CGSize(width: end.width / 2, height: end.height / 2)
            })
        expectNoDifference(midpoint.map(\.opacity), Array(repeating: 1, count: 11))
        expectNoDifference(ParticleEmitter.spray.particles(of: burst), particles)
    }

    @Test func aParticleLeavesItsOriginClearAndEndsWithinItsDistance() async {
        await propertyCheck(
            input: Gen.int(in: 0...10), Gen.int(in: 1...4_000),
            perform: { index, burst in
                let emitter = ParticleEmitter.spray
                let particle = emitter.particles(of: burst)[index]
                let (start, end) = (particle.pose(at: 0), particle.pose(at: 1))
                expectNoDifference(start.offset, .zero)
                expectNoDifference([start.opacity, end.opacity], [0, 0])
                #expect((39.999...90.001).contains(hypot(end.offset.width, end.offset.height)))
                #expect(emitter.scale.contains(particle.scale))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func noTwoParticlesOfABurstShareAWay() {
        let places = ParticleEmitter.spray.particles(of: 7).map { particle in particle.pose(at: 1).offset.width }
        expectNoDifference(Set(places).count, 11)
    }

    @Test func burstsKeepTheirNewestLimitAndRetireAtDeadline() {
        let start = AnyClock(TestClock()).now
        var bursts = [0.0, 0.5, 1].reduce(Bursts()) { prior, delay in prior.launching(at: start.advanced(by: .seconds(delay)), lasting: 1, limit: 2, particles: ParticleEmitter.spray.particles(of:)) }
        expectNoDifference(bursts.launching(at: start, lasting: .infinity, limit: 1, particles: ParticleEmitter.rise.particles(of:)), bursts)
        expectNoDifference(bursts.flying.map(\.id), [2, 3])
        expectNoDifference(bursts.deadline, start.advanced(by: .seconds(1.5)))
        bursts.retire(at: start.advanced(by: .seconds(1.5)))
        expectNoDifference(bursts.flying.map(\.id), [3])
        bursts.retire(at: start.advanced(by: .seconds(2)))
        expectNoDifference(bursts.deadline, nil)
    }
}
