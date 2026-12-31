internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct JSONMergePatchTests {
    private static let documents = ["7", "[1,2]", #"{}"#, #"{"a":"b"}"#, #"{"a":{"b":"c"},"d":[1,2]}"#, #"{"a":{"b":{"c":1},"e":true}}"#, #"{"a":{},"d":[2,1]}"#]

    @Test(arguments: [
        (#"{"a":"b"}"#, #"{"a":"c"}"#, #"{"a":"c"}"#), (#"{"a":"b"}"#, #"{"b":"c"}"#, #"{"a":"b","b":"c"}"#), (#"{"a":"b"}"#, #"{"a":null}"#, "{}"),
        (#"{"a":"b","b":"c"}"#, #"{"a":null}"#, #"{"b":"c"}"#), (#"{"a":["b"]}"#, #"{"a":"c"}"#, #"{"a":"c"}"#), (#"{"a":"c"}"#, #"{"a":["b"]}"#, #"{"a":["b"]}"#),
        (#"{"a":{"b":"c"}}"#, #"{"a":{"b":"d","c":null}}"#, #"{"a":{"b":"d"}}"#), (#"{"a":[{"b":"c"}]}"#, #"{"a":[1]}"#, #"{"a":[1]}"#), (#"["a","b"]"#, #"["c","d"]"#, #"["c","d"]"#),
        (#"{"a":"b"}"#, #"["c"]"#, #"["c"]"#), (#"{"a":"foo"}"#, "null", "null"), (#"{"a":"foo"}"#, #""bar""#, #""bar""#), (#"{"e":null}"#, #"{"a":1}"#, #"{"e":null,"a":1}"#),
        ("[1,2]", #"{"a":"b","c":null}"#, #"{"a":"b"}"#), ("{}", #"{"a":{"bb":{"ccc":null}}}"#, #"{"a":{"bb":{}}}"#)
    ]) func appliesAPatchAsAppendixAOfRFC7396States(original: String, patch: String, result: String) throws {
        let patched = try decoded(JSONValue.self, original).applying(decoded(JSONValue.self, patch))
        expectNoDifference(patched, try decoded(JSONValue.self, result))
    }

    @Test(arguments: documents, documents) func aPatchLeadsFromOneDocumentToTheOther(from: String, to: String) throws {
        let (original, target) = try (decoded(JSONValue.self, from), decoded(JSONValue.self, to))
        let patch = try original.patch(to: target)
        #expect((patch == nil) == (original == target))
        expectNoDifference(patch.map(original.applying) ?? original, target)
    }

    @Test(arguments: [
        (#"{"a":null,"b":1}"#, #"{"a":null,"b":2}"#, #"{"b":2}"#), (#"{"a":{"x":1,"y":2},"b":[1]}"#, #"{"a":{"x":1},"b":[null]}"#, #"{"a":{"y":null},"b":[null]}"#),
        (#"{"a":1,"b":true}"#, #"{"a":{}}"#, #"{"a":{},"b":null}"#)
    ]) func writesOnlyTheChangedMembers(from: String, to: String, expected: String) throws {
        let patch = try decoded(JSONValue.self, from).patch(to: decoded(JSONValue.self, to))
        expectNoDifference(patch, try decoded(JSONValue.self, expected))
    }

    @Test func distinguishesUnchangedScalarFromReplacementWithEmptyObject() throws {
        expectNoDifference(try JSONValue.integer(7).patch(to: .integer(7)), nil)
        expectNoDifference(try JSONValue.integer(7).patch(to: .object([:])), .object([:]))
        expectNoDifference(JSONValue.integer(7).applying(.object([:])), .object([:]))
    }

    @Test(arguments: [("{}", #"{"a":null}"#), (#"{"a":"b"}"#, #"{"a":null}"#), (#"{"a":1}"#, #"{"a":{"b":null}}"#)]) func refusesATargetWhoseNullAPatchReadsAsRemoval(from: String, to: String) throws {
        let (original, target) = try (decoded(JSONValue.self, from), decoded(JSONValue.self, to))
        let error = try #require(throws: CodingError.self) { try original.patch(to: target) }
        #expect(error.nullInMergePatch != nil)
    }
}
