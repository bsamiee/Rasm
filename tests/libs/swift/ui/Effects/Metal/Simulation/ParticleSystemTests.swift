internal import CoreGraphics
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import SimulationLayout
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ParticleSystemTests {
    @Test(arguments: [(57, 3.4, 193), (92, 1.4, 128)] as [(Float, Float, UInt32)]) func aStreamStandsFullInItsFirstFrame(_ rate: Float, _ life: Float, _ born: UInt32) async throws {
        let black = try GPU.current.device.texture(.rgba16, 64, 64) { _, _ in SIMD4(0, 0, 0, 1) }
        func light(of emission: simulation_particle_emission, at time: Double) async throws -> Float {
            let middle = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
            let system = ParticleSystem(sources: [.burst(in: middle, emission, of: .init(life: life...life, radius: 0.02...0.02))], looks: [.glowing([[.white]], fadeStart: 1)])
            return try await system.drawn(over: black, as: .rgba16, context: EffectContext(time: time, destination: .extendedLinearSRGB)).values.reduce(0) { sum, pixel in sum + Float(pixel.x) }
        }
        let (first, expected) = (try await light(of: .init(rate: rate), at: 0), try await light(of: .init(burst: born), at: 0.1))
        #expect(expected > 0)
        #expect(abs(first / expected - 1) < 0.02)
    }
}
