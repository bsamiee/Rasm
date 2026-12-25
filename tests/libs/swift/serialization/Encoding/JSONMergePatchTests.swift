internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct JSONMergePatchTests {
    @Test(arguments: [
        (#"{"a":"b"}"#, #"{"a":"c"}"#, #"{"a":"c"}"#), (#"{"a":"b"}"#, #"{"b":"c"}"#, #"{"a":"b","b":"c"}"#), (#"{"a":"b"}"#, #"{"a":null}"#, "{}"),
        (#"{"a":"b","b":"c"}"#, #"{"a":null}"#, #"{"b":"c"}"#), (#"{"a":["b"]}"#, #"{"a":"c"}"#, #"{"a":"c"}"#), (#"{"a":"c"}"#, #"{"a":["b"]}"#, #"{"a":["b"]}"#),
        (#"{"a":{"b":"c"}}"#, #"{"a":{"b":"d","c":null}}"#, #"{"a":{"b":"d"}}"#), (#"{"a":[{"b":"c"}]}"#, #"{"a":[1]}"#, #"{"a":[1]}"#), (#"["a","b"]"#, #"["c","d"]"#, #"["c","d"]"#),
        (#"{"a":"b"}"#, #"["c"]"#, #"["c"]"#), (#"{"a":"foo"}"#, "null", "null"), (#"{"a":"foo"}"#, #""bar""#, #""bar""#), (#"{"e":null}"#, #"{"a":1}"#, #"{"e":null,"a":1}"#),
        ("[1,2]", #"{"a":"b","c":null}"#, #"{"a":"b"}"#), ("{}", #"{"a":{"bb":{"ccc":null}}}"#, #"{"a":{"bb":{}}}"#)
    ]) func appliesAPatchAsAppendixAOfRFC7396States(original: String, patch: String, result: String) throws {
        let patched = try json(original).applying(json(patch))
        expectNoDifference(patched, try json(result))
    }

    private static let documents = [#"{}"#, #"{"a":"b"}"#, #"{"a":{"b":"c"},"d":[1,2]}"#, #"{"a":{"b":{"c":1},"e":true}}"#, #"{"a":{},"d":[2,1]}"#]

    @Test(arguments: documents, documents) func aPatchLeadsFromOneDocumentToTheOther(from: String, to: String) throws {
        let (original, target) = try (json(from), json(to))
        let patch = try original.patch(to: target)
        #expect((patch == nil) == (original == target))
        expectNoDifference(original.applying(patch ?? .object([:])), target)
    }

    @Test(arguments: [("{}", #"{"a":null}"#), (#"{"a":"b"}"#, #"{"a":null}"#), (#"{"a":1}"#, #"{"a":{"b":null}}"#)]) func refusesATargetWhoseNullAPatchReadsAsRemoval(from: String, to: String) throws {
        let (original, target) = try (json(from), json(to))
        #expect(throws: CodingError.self) { try original.patch(to: target) }
    }
}
