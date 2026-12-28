internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct OutlineLightTests {
    @Test func theBandsOfAnOutlineLightAddUpToItsBeam() {
        let light = OutlineLight(beam: [.init(location: 0.1, strength: 0), .init(location: 0.5, strength: 0.8), .init(location: 0.6, strength: 0)], bands: 64)
        let shares = [(0.05, 0), (0.3, 0.4), (0.5, 0.8), (0.55, 0.4), (0.9, 0)].map { place, strength in
            let clear = light.dashes.lazy.filter { dash in dash.start <= place && place <= dash.start + dash.length }.reduce(1) { clear, dash in clear * (1 - dash.opacity) }
            return abs((1 - clear) - strength)
        }
        #expect(shares.allSatisfy { error in error <= 0.8 / 64 + 1e-9 })
    }
}
