internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct VoiceActivityTests {
    @Test func activityComesOutTheSameInAnyStepsOfTime() {
        func advanced(_ activity: VoiceActivity, by seconds: Double) -> VoiceActivity { activity.advancing(by: seconds, toward: .speaking, level: 0.8, bands: SIMD3(0.2, 0.5, 0.9)) }
        let whole = advanced(VoiceActivity(), by: 0.3)
        let parted = advanced(advanced(VoiceActivity(), by: 0.07), by: 0.23)
        #expect(abs(whole.phase - parted.phase) < 1e-12)
        #expect(abs(whole.level - parted.level) < 1e-12)
        #expect(simd_distance(whole.bands, parted.bands) < 1e-12)
        #expect(simd_distance(whole.mix, parted.mix) < 1e-12)
    }
}
