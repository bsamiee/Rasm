import Carbon.OpenScripting
import CasePathsCore
import CoreServices.AE
import CustomDump
internal import Encoding
import Foundation
import PropertyBased
import TestSupport
import Testing

@testable import Applications

// --- [OPERATIONS] ----------------------------------------------------------------------

private func json(_ value: AppleEventValue) throws -> String? { String(bytes: try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(value), encoding: .utf8) }

// --- [FIXTURES] ------------------------------------------------------------------------

private let dictionary = Result {
    try ScriptingDictionary(
        definition: Data(
            #"<dictionary title="Fixture"><suite name="Fixture" code="Fixt"><enumeration name="script language" code="Fsla"><enumerator name="javascript" code="Fjvs"/></enumeration></suite></dictionary>"#
                .utf8))
}

private let scalar = Gen<AppleEventValue>.oneOf(
    Gen.always(AppleEventValue.null), Gen.bool.map(AppleEventValue.bool), Gen.double(in: -1e15...1e15).map(AppleEventValue.number), Gen.letterOrNumber.string(of: 0...12).map(AppleEventValue.text))

private let wire: [(AppleEventValue, String)] = [
    (.list([.null, .bool(true), .number(2.5), .text("A4")]), #"[null,true,2.5,"A4"]"#), (.record(type: DescType(typeAERecord), fields: ["name": .text("A4")]), #"{"name":"A4"}"#),
    (.record(type: 0x4664_6F63, fields: ["name": .text("A4")]), #"{"_tag":"record","fields":{"name":"A4"},"type":"Fdoc"}"#), (.type("page"), #"{"_tag":"type","name":"page"}"#),
    (.enumerator("javascript"), #"{"_tag":"enumerator","name":"javascript"}"#), (.file(URL(filePath: "/tmp/proof.pdf")), #"{"_tag":"file","url":"file:///tmp/proof.pdf"}"#),
    (.opaque(type: 0x0000_0001, data: Data("A4".utf8), value: nil), #"{"_tag":"opaque","data":"QTQ=","type":"0x00000001"}"#),
    (.specifier(class: "page", form: .index, key: .number(2), container: .null), #"{"_tag":"specifier","class":"page","container":null,"form":"index","key":2}"#)
]

private let ordinals: [(AppleEventValue.KeyForm, String, DescType, FourCharCode)] = [
    (.index, "first", DescType(typeAbsoluteOrdinal), FourCharCode(kAEFirst)), (.index, "every", DescType(typeAbsoluteOrdinal), FourCharCode(kAEAll)),
    (.relative, "next", DescType(typeEnumerated), FourCharCode(kAENext)), (.relative, "previous", DescType(typeEnumerated), FourCharCode(kAEPrevious))
]

private let texts: [(String, DescType)] = [("javascript", DescType(typeEnumerated)), ("Fjvs", DescType(typeEnumerated)), ("Fred", DescType(typeUnicodeText))]

private let numbers: [(Double, DescType)] = [(7, DescType(typeSInt32)), (0x1p32, DescType(typeSInt64)), (-0x1p53, DescType(typeSInt64)), (2.5, DescType(typeIEEE64BitFloatingPoint))]

private let integers: [(DescType, [UInt8], Double?)] = [
    (DescType(typeSInt64), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00], 0x1p53), (DescType(typeSInt64), [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00], nil),
    (DescType(typeSInt64), [0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00], 0x1p53 + 2), (DescType(typeSInt64), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80], -0x1p63),
    (DescType(typeSInt64), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F], nil), (DescType(typeSInt64), [0x01, 0x00, 0x00, 0x00], nil),
    (DescType(typeUInt64), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80], 0x1p63), (DescType(typeUInt64), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], nil)
]

private func makeProofFile() throws -> URL {
    let created = try TemporaryFolder.current.url.appending(component: "proof.pdf")
    try Data("A4".utf8).write(to: created)
    return URL(filePath: try #require(created.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct AppleEventValueTests {
    @Test func readsBackEveryScalarAndListItEncodesAsADescriptor() async throws {
        let dictionary = try dictionary.get()
        await propertyCheck(
            input: Gen.oneOf(scalar, scalar.array(of: 0...6).map(AppleEventValue.list)),
            perform: { value in
                let read = AppleEventValue(try value.descriptor(as: [], in: dictionary), in: dictionary)
                expectNoDifference(try json(read), try json(value))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: wire) func encodesAndDecodesTheWireFormOfTheClientContract(value: AppleEventValue, form: String) throws {
        expectNoDifference(try json(value), form)
        expectNoDifference(try json(JSONDecoder().decode(AppleEventValue.self, from: Data(form.utf8))), form)
    }

    @Test func decodesASpecifierWithoutAContainerAsOneOnTheApplication() throws {
        let read = try JSONDecoder().decode(AppleEventValue.self, from: Data(#"{"_tag":"specifier","class":"page","form":"index","key":2}"#.utf8))
        expectNoDifference(try json(read), #"{"_tag":"specifier","class":"page","container":null,"form":"index","key":2}"#)
    }

    @Test func encodesADateInItsWireFormWhateverTheEncodersDateStrategy() throws {
        let date = AppleEventValue.date(Date(timeIntervalSince1970: 86_400))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(date)
        expectNoDifference(String(bytes: encoded, encoding: .utf8), #"{"_tag":"date","date":"1970-01-02T00:00:00.000Z"}"#)
        expectNoDifference(try json(JSONDecoder().decode(AppleEventValue.self, from: encoded)), try json(date))
    }

    @Test(arguments: ordinals) func sendsAnOrdinalAsTheKeyDataItsFormDeclaresAndReadsItBackAsItsName(form: AppleEventValue.KeyForm, text: String, type: DescType, code: FourCharCode) throws {
        let value = AppleEventValue.specifier(class: "cpar", form: form, key: .text(text), container: .null)
        let specifier = try value.descriptor(as: [], in: dictionary.get())
        let data = try #require(specifier.forKeyword(AEKeyword(keyAEKeyData)))
        expectNoDifference(data.descriptorType, type)
        expectNoDifference(data.enumCodeValue, code)
        expectNoDifference(try json(AppleEventValue(specifier, in: dictionary.get())), try json(value))
    }

    @Test func sendsAPropertySpecifierWithThePropertyClassWhateverTheWantedName() throws {
        let specifier = try AppleEventValue.specifier(class: "name", form: .property, key: .type("pnam"), container: .null).descriptor(as: [], in: dictionary.get())
        expectNoDifference(specifier.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue, FourCharCode(cProperty))
    }

    @Test(arguments: integers) func readsA64BitIntegerAsANumberOnlyWhenADoubleHoldsItExactly(type: DescType, bytes: [UInt8], number: Double?) throws {
        let data = Data(bytes)
        let read = AppleEventValue(try #require(NSAppleEventDescriptor(descriptorType: type, data: data)), in: try dictionary.get())
        switch read {
        case .number(let value): expectNoDifference(value, number)
        case .opaque(let opaqueType, let opaqueData, _):
            expectNoDifference(nil, number)
            expectNoDifference(opaqueType, type)
            expectNoDifference(opaqueData, data)
        default: Issue.record("Read \(String(customDumping: read))")
        }
    }

    @Test(arguments: numbers) func sendsAnIdentifierAsTheWholeNumberItIs(number: Double, type: DescType) throws {
        let specifier = try AppleEventValue.specifier(class: "cpar", form: .id, key: .number(number), container: .null).descriptor(as: [], in: dictionary.get())
        let key = try #require(specifier.forKeyword(AEKeyword(keyAEKeyData)))
        expectNoDifference(key.descriptorType, type)
        expectNoDifference(try json(AppleEventValue(key, in: dictionary.get())), try json(.number(number)))
    }

    @Test func preservesTheLastDecodedReplyValueAndTheFirstOpaqueValue() throws {
        let clipped = NSAppleEventDescriptor(string: "one level deeper")
        let boundary = NSAppleEventDescriptor.list([NSAppleEventDescriptor(string: "last decoded value"), .list([clipped])])
        let nested = (0..<127).reduce(boundary) { inner, _ in NSAppleEventDescriptor.list([inner]) }
        let levels = Array(sequence(first: AppleEventValue(nested, in: try dictionary.get())) { value in value.list?.last })
        expectNoDifference(levels.count, 130)
        let accepted = try #require(levels.dropLast(2).last?.list?.first)
        expectNoDifference(try json(accepted), #""last decoded value""#)
        let refused = try #require(levels.last)
        switch refused {
        case .opaque(let type, let data, _):
            expectNoDifference(type, clipped.descriptorType)
            expectNoDifference(data, clipped.data)
        default: Issue.record("Decoded the clipped descriptor as \(String(customDumping: refused))")
        }
    }

    @Test(arguments: texts) func sendsTextAsAnEnumeratorOnlyWhenItsParameterTypeDeclaresIt(text: String, type: DescType) throws {
        expectNoDifference(try AppleEventValue.text(text).descriptor(as: ["script language", "text"], in: dictionary.get()).descriptorType, type)
    }

    @Test(.temporaryFolder) func sendsAFileToAnAliasParameterAsAnAliasReadBackAsThatFile() throws {
        let file = try makeProofFile()
        let sent = try AppleEventValue.file(file).descriptor(as: ["alias"], in: dictionary.get())
        expectNoDifference(sent.descriptorType, DescType(typeAlias))
        expectNoDifference(try json(AppleEventValue(sent, in: dictionary.get())), try json(.file(file)))
    }

    @Test func readsTheMissingValueAsNull() throws { expectNoDifference(try json(AppleEventValue(NSAppleEventDescriptor(typeCode: FourCharCode(cMissingValue)), in: dictionary.get())), "null") }

    @Test func keepsTheUserFieldsOfARecordBesideItsKeyedFields() throws {
        let record = AppleEventValue.record(type: DescType(typeAERecord), fields: ["pnam": .text("A4"), "proof copy": .bool(true)])
        let sent = try record.descriptor(as: [], in: dictionary.get())
        expectNoDifference(sent.forKeyword(AEKeyword(keyASUserRecordFields))?.numberOfItems, 2)
        expectNoDifference(try json(AppleEventValue(sent, in: dictionary.get())), try json(record))
    }

    @Test(.temporaryFolder) func readsKeywordAndBookmarkDescriptorsAsTheTypeAndFileTheyHold() throws {
        let file = try makeProofFile()
        let keyword = try #require(NSAppleEventDescriptor(descriptorType: DescType(typeKeyword), data: NSAppleEventDescriptor(typeCode: AEKeyword(pName)).data))
        let bookmark = try #require(NSAppleEventDescriptor(descriptorType: DescType(typeBookmarkData), data: file.bookmarkData()))
        expectNoDifference(try json(AppleEventValue(keyword, in: dictionary.get())), try json(.type("pnam")))
        expectNoDifference(try json(AppleEventValue(bookmark, in: dictionary.get())), try json(.file(file)))
    }
}
