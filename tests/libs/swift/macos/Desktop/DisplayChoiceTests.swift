internal import CustomDump
internal import Desktop
internal import Foundation
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplayChoiceTests {
    @Test func savedDisplaysUseNamesOrAnIdentifierAndRejectUnknownNames() throws {
        let saved = Data(#"["focused","menuBar","notched","6130e716-492d-4eac-81be-c9f67ee73a47"]"#.utf8)
        let id = try #require(UUID(uuidString: "6130E716-492D-4EAC-81BE-C9F67EE73A47"))
        #expect(DisplayChoice(rawValue: "largest") == nil)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(DisplayChoice.self, from: Data(#""largest""#.utf8)) }
        let choices = try JSONDecoder().decode([DisplayChoice].self, from: saved)
        expectNoDifference(choices, [.focused, .menuBar, .notched, .id(id)])
        let names = try JSONDecoder().decode([String].self, from: JSONEncoder().encode(choices))
        expectNoDifference(names, ["focused", "menuBar", "notched", id.uuidString])
    }
}
