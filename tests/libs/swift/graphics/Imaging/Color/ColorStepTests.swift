internal import CustomDump
internal import Foundation
internal import Rendering
internal import Testing

@testable internal import Imaging

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorStepTests {
    @Test func aGradeReadsBackAsItWasSaved() throws {
        let grade: [ColorStep] = [
            .exposure(stops: 1.5), .range(gain: 2), .curves(master: [SIMD3(0, 0, 1), SIMD3(0.5, 0.4, 1), SIMD3(1, 1, 1)]).share(0.5), .cdl(slope: SIMD3(1.1, 1, 0.9)), .gamutCheck
        ]
        try expectNoDifference(JSONDecoder().decode([ColorStep].self, from: JSONEncoder().encode(grade)), grade)
    }

    @Test func aStepThatFollowsAFieldIsNotSavedAsIfItStoodStill() {
        let ramp = Following(.ramp(from: .zero, to: SIMD3(1, 0, 0)))
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(ColorStep.exposure(stops: 1).limited(to: ramp)) }
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(ColorStep.exposure(stops: 1, .varying(\.stops, following: ramp))) }
    }

    @Test func aStepNobodyKnowsIsRefused() {
        let saved = Data(#"{"function": "imaging_sepia", "space": 1, "share": 1}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ColorStep.self, from: saved) }
    }
}
