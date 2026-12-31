internal import CustomDump
internal import Desktop
internal import Foundation
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Test func aSavedDisplayChoiceComesBackAndOneOfANewerBuildIsNotched() throws {
    let choices: [DisplayChoice] = [.notched, .focused, .menuBar, .id(UUID())]
    expectNoDifference(try JSONDecoder().decode([DisplayChoice].self, from: JSONEncoder().encode(choices)), choices)
    expectNoDifference(try JSONDecoder().decode([DisplayChoice].self, from: Data(#"["largest"]"#.utf8)), [.notched])
}
