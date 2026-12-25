internal import AppKit
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct AppearanceChoiceTests {
    @Test func eachChoiceSetsItsAppearanceAndSystemSetsNone() { expectNoDifference(AppearanceChoice.allCases.map { choice in choice.appearance?.name }, [nil, .aqua, .darkAqua]) }
}
