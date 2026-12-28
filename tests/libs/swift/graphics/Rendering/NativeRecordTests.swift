internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Iris: BitwiseCopyable {
    var blades: UInt16 = 0
    var turn: Float = 0
}

private struct Lens: NativeRecord {
    var iris = Iris()
    var bands = SIMD4<Float>.zero
    var reach: Float = .infinity
    var squeeze: Float16 = 1
}

// --- [TESTS] ---------------------------------------------------------------------------

struct NativeRecordTests {
    private let lens = Lens(iris: Iris(blades: 9, turn: 0.35), bands: SIMD4(0.61, 0, -0.465, 1e-7), reach: 12, squeeze: 1.5)

    @Test func storesTheNumbersThatDepartFromAnEmptyRecordAndReadsThemBack() throws {
        let stored = try JSONEncoder().encode(lens)
        let expected = #"{"bands":[0.61,0,-0.465,1e-7],"iris.blades":[9],"iris.turn":[0.35],"reach":[12],"squeeze":[1.5]}"#
        try expectNoDifference(JSONDecoder().decode([String: [Double]].self, from: stored), JSONDecoder().decode([String: [Double]].self, from: Data(expected.utf8)))
        try #expect(JSONDecoder().decode(Lens.self, from: stored) == lens)
        try #expect(JSONEncoder().encode(Lens()) == Data("{}".utf8))
    }

    @Test func keepsANumberWithoutAnEnd() throws {
        let endless = lens.with { lens in lens.bands.x = -.infinity }
        try #expect(JSONDecoder().decode(Lens.self, from: JSONEncoder().encode(endless)) == endless)
    }

    @Test(arguments: [#"{"iris.sides": [6]}"#, #"{"bands": [1, 2]}"#, #"{"iris.blades": [-1]}"#, #"{"reach": ["wide"]}"#]) func refusesANumberTheRecordCannotHold(document: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Lens.self, from: Data(document.utf8)) }
    }
}
