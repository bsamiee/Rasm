internal import CustomDump
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Dial: NativeRecord {
    var share: Float = 1
    var turns: Int32 = 0
    var tint: SIMD3<Float> = .zero

    static let listing = #"""
        [
            { "path": "share", "title": "Share", "meaning": "How much of it shows", "kind": "number", "scalar": "float32", "least": 0.100000001, "most": 1, "usual_least": 0.200000003 },
            { "path": "turns", "title": "Turns", "kind": "number", "scalar": "int32", "least": -4, "most": 4 },
            { "path": "tint", "title": "Tint", "kind": "color", "scalar": "float32", "lanes": 3, "least": 0, "most": 1 }
        ]
        """#
}

private struct Panel: NativeRecord {
    var first = Dial()
    var second = Dial()
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RecordParameterTests {
    @Test func aSliderReadsTheRangeOfANumberByItsMember() throws {
        let share = try #require(Dial.parameter(\.share))
        expectNoDifference([share.limits, share.usual], [0.1...1, 0.2...1])
        expectNoDifference([share.title, share.meaning], ["Share", "How much of it shows"])
        expectNoDifference(Array(Panel.parameters.keys), ["first.share", "first.turns", "first.tint", "second.share", "second.turns", "second.tint"])
    }

    @Test func holdsEachNumberToItsRangeAndKeepsAColorOfAWiderGamut() {
        let tint = SIMD3<Float>(1.2, -0.1, 0)
        expectNoDifference(Panel(first: Dial(share: -3), second: Dial(share: 300, turns: -9, tint: tint)).held, Panel(first: Dial(share: 0.1), second: Dial(turns: -4, tint: tint)))
    }

    @Test func namesEachNumberOutsideItsRange() {
        expectNoDifference(
            Panel(first: Dial(share: .nan), second: Dial(share: 300, turns: -9)).refusals,
            [
                .init(.invalid, at: "Panel.first.share", stating: "Share is not a number"), .init(.outside(0.1...1), at: "Panel.second.share", stating: "Share is 300, and takes 0.1 to 1"),
                .init(.outside(-4...4), at: "Panel.second.turns", stating: "Turns is -9, and takes -4 to 4")
            ])
    }

    @Test(arguments: [0.1, 1]) func takesALimitItself(share: Float) { expectNoDifference(Dial(share: share).refusals, []) }
}
