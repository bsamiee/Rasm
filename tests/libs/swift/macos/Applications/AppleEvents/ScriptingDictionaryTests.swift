import CasePathsCore
import CoreServices.AE
import CustomDump
import Encoding
import Foundation
import Search
import Testing

@testable import Applications

// --- [OPERATIONS] ----------------------------------------------------------------------

private func desiredClass(_ value: AppleEventValue, in dictionary: ScriptingDictionary) throws -> String? {
    try value.descriptor(as: [], in: dictionary).forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue.codeString
}

private func candidates(_ value: AppleEventValue, in dictionary: ScriptingDictionary) -> [String] {
    do {
        _ = try value.descriptor(as: [], in: dictionary)
        return []
    } catch { return error.errors.flatMap { failure in failure[case: \.unmatched]?.candidates ?? [] } }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Row: Decodable {
    let name: String
    let code: String
    let optional: Bool?
    let parameters: [Self]?
    let enumerators: [Self]?
}

private struct Listing: Decodable {
    let command: [Row]
    let scriptCandidates: [Row]
    let `class`: [Row]
}

private let definition = Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <dictionary title="Fixture">
        <suite name="Standard Suite" code="core">
            <command name="open" code="aevtodoc">
                <synonym name="launch file"/>
                <direct-parameter type="file" optional="yes"/>
            </command>
            <command name="purge" code="Fixtprge" hidden="yes"/>
            <command name="do script" code="miscdosc">
                <direct-parameter type="text"/>
                <parameter name="language" code="Lang" optional="yes">
                    <type type="script language"/>
                    <type type="save options"/>
                    <synonym name="runtime"/>
                </parameter>
            </command>
            <class name="application" code="capp">
                <element type="document"/>
                <property name="name" code="pnam" type="text"/>
            </class>
            <class name="item" code="cobj">
                <property name="name" code="pnam" type="text"/>
            </class>
            <class name="document" code="docu" inherits="item">
                <synonym name="file document"/>
                <element type="page"/>
                <contents type="text"/>
                <property name="modified" code="imod" type="boolean">
                    <synonym code="Fmod"/>
                </property>
            </class>
            <class name="page" code="Fpag" plural="page list" inherits="item"/>
            <class name="spread" code="Fspr" hidden="yes"/>
            <class-extension extends="document">
                <element type="spread"/>
                <property name="page count" code="Fpgc" type="integer">
                    <synonym name="pages total"/>
                </property>
            </class-extension>
            <enumeration name="script language" code="Fsla">
                <enumerator name="javascript" code="Fjvs"/>
                <enumerator name="uxpscript" code="USLg"/>
            </enumeration>
            <enumeration name="save options" code="savo">
                <enumerator name="yes" code="yes "/>
                <enumerator name="no" code="no  "/>
            </enumeration>
        </suite>
    </dictionary>
    """.utf8)

private let spellings: [(String, FourCharCode?)] = [
    ("pnam", 0x706E_616D), ("0x00000001", 0x0000_0001), ("0x12", 0x3078_3132), ("\u{00A9}opy", 0xA96F_7079), ("0x0000000G", nil), ("pnam ", nil), ("tell application \"Fixture\" to get name", nil)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ScriptingDictionaryTests {
    let dictionary: ScriptingDictionary

    init() throws { dictionary = try ScriptingDictionary(definition: definition) }

    @Test func listsVisibleTermsAlone() throws {
        let listing = try JSONDecoder().decode(Listing.self, from: JSONEncoder().encode(dictionary))
        expectNoDifference(listing.command.map(\.name), ["open", "do script"])
        expectNoDifference(listing.class.map(\.name), ["application", "item", "document", "page"])
    }

    @Test func resolvesCommandsByName() throws {
        let open = try dictionary.command(.name("launch file"), taking: [])
        expectNoDifference(open.name, "open")
        expectNoDifference(open.parameters.first?.isOptional, true)
        expectNoDifference(try dictionary.command(.script, taking: ["runtime"]).name, "do script")
        #expect(throws: ApplicationError.self) { try dictionary.command(.script, taking: ["language", "runtime"]) }
    }

    @Test func resolvesClassesByPluralAndSynonym() throws {
        let document = AppleEventValue.specifier(class: "documents", form: .index, key: .number(1), container: .null)
        expectNoDifference(try desiredClass(document, in: dictionary), "docu")
        expectNoDifference(try desiredClass(.specifier(class: "page list", form: .index, key: .number(1), container: document), in: dictionary), "Fpag")
        expectNoDifference(try desiredClass(.specifier(class: "spread", form: .index, key: .number(1), container: document), in: dictionary), "Fspr")
        expectNoDifference(try AppleEventValue.type("file document").descriptor(as: [], in: dictionary).typeCodeValue.codeString, "docu")
        expectNoDifference(try desiredClass(.specifier(class: "file documents", form: .index, key: .number(1), container: .null), in: dictionary), "docu")
    }

    @Test func listsContainerElementsFirstAmongCandidates() {
        let document = AppleEventValue.specifier(class: "documents", form: .index, key: .number(1), container: .null)
        let listed = candidates(.specifier(class: "pages", form: .index, key: .number(1), container: document), in: dictionary)
        expectNoDifference(listed.first, "page")
        expectNoDifference(listed.contains("spread"), false)
    }

    @Test func readsPropertiesBySynonym() throws {
        expectNoDifference(try AppleEventValue.type("pages total").descriptor(as: [], in: dictionary).typeCodeValue.codeString, "Fpgc")
        let decoded = AppleEventValue(NSAppleEventDescriptor(typeCode: try #require(FourCharCode(codeString: "Fmod"))), in: dictionary)
        expectNoDifference(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(decoded)), .object(["_tag": .string("type"), "name": .string("modified")]))
    }

    @Test func readsAContentsElementAsTheContentsPropertyWhereItStatesNoNameOrCode() throws {
        expectNoDifference(try AppleEventValue.type("contents").descriptor(as: [], in: dictionary).typeCodeValue.codeString, "pcnt")
    }

    @Test func listsTheEnumeratorsOfAParameterByTypeNameThenDeclarationOrder() throws {
        let listing = try JSONDecoder().decode(Listing.self, from: JSONEncoder().encode(dictionary))
        let script = listing.command.first { command in command.name == "do script" }
        let language = script?.parameters?.first { parameter in parameter.name == "language" }
        expectNoDifference(language?.enumerators?.map(\.name), ["yes", "no", "javascript", "uxpscript"])
    }

    @Test(arguments: spellings) func readsEachCodeSpellingTheScriptingDefinitionAllows(text: String, code: FourCharCode?) {
        expectNoDifference(FourCharCode(codeString: text), code)
        expectNoDifference(code.map(\.codeString).flatMap(FourCharCode.init(codeString:)), code)
    }

    @Test func resolvesTextAgainstEveryEnumerationTypingTheParameter() throws {
        let types: Set<ScriptingDictionary.TypeName> = ["script language", "save options"]
        expectNoDifference(try AppleEventValue.text("yes").descriptor(as: types, in: dictionary).enumCodeValue, FourCharCode(kAEYes))
        expectNoDifference(try AppleEventValue.text("uxpscript").descriptor(as: types, in: dictionary).enumCodeValue, try #require(FourCharCode(codeString: "USLg")))
        expectNoDifference(try AppleEventValue.text("yes").descriptor(as: ["script language"], in: dictionary).descriptorType, DescType(typeUnicodeText))
    }

    @Test func inheritsEachPropertyOnceFromClassesThatInheritEachOther() throws {
        let cyclic = Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <dictionary title="Cyclic">
                <suite name="Core" code="core">
                    <class name="alpha" code="Falp" inherits="beta"><property name="alphaProp" code="Fapr" type="text"/></class>
                    <class name="beta" code="Fbet" inherits="gamma"><property name="betaProp" code="Fbpr" type="integer"/></class>
                    <class name="gamma" code="Fgam" inherits="alpha"><property name="gammaProp" code="Fgpr" type="boolean"/></class>
                </suite>
            </dictionary>
            """.utf8)
        let parsed = try ScriptingDictionary(definition: cyclic)
        let property = { (name: String) in
            AppleEventValue.specifier(class: name, form: .property, key: .type(name), container: .specifier(class: "alpha", form: .index, key: .number(1), container: .null))
        }
        let codes = try ["alphaProp", "betaProp", "gammaProp"].map { name in try property(name).descriptor(as: [], in: parsed).forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue.codeString }
        expectNoDifference(codes, ["Fapr", "Fbpr", "Fgpr"])
        expectNoDifference(candidates(property("missing"), in: parsed), ["alphaProp", "betaProp", "gammaProp"])
    }

    @Test func sendsTheAdvertisedEventCodeEvenWhenTwoScriptCommandsShareAName() throws {
        let dual = Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <dictionary title="Dual">
                <suite name="Misc" code="misc">
                    <command name="run source" code="miscdosc">
                        <direct-parameter type="text"/>
                        <parameter name="from" code="src " type="text"><synonym code="orig"/></parameter>
                        <parameter name="dialogs" code="dlog" type="boolean" optional="yes"/>
                    </command>
                    <command name="run source" code="miscDjxM">
                        <direct-parameter type="text"/>
                        <parameter name="with arguments" code="jarg" optional="yes">
                            <type type="text" list="yes"/>
                        </parameter>
                        <result type="text"/>
                    </command>
                </suite>
            </dictionary>
            """.utf8)
        let parsed = try ScriptingDictionary(definition: dual)
        let listing = try JSONDecoder().decode(Listing.self, from: JSONEncoder().encode(parsed))
        expectNoDifference(listing.scriptCandidates.map(\.code), ["miscDjxM", "miscdosc"])
        expectNoDifference(try parsed.command(.script, taking: ["direct"]).eventID, 0x446A_784D)
        expectNoDifference(try parsed.command(.script).eventID, 0x446A_784D)

        let candidate = try #require(listing.scriptCandidates.last)
        expectNoDifference(candidate.parameters?.first { parameter in parameter.name == "from" }?.optional, false)
        expectNoDifference(candidate.parameters?.first { parameter in parameter.name == "dialogs" }?.optional, true)
        let query = try #require(ScriptingDictionary.Command.Query(eventCode: candidate.code))
        let arguments: [String: AppleEventValue] = ["direct": .text("sample source"), "0x73726320": .text("fixture document")]
        let command = try parsed.command(query, taking: Set(arguments.keys))
        expectNoDifference(try parsed.command(query, taking: ["direct", "orig"]), command)
        #expect(throws: ApplicationError.encodingFailed) { try parsed.event(command, ["from": .text("fixture document")], to: 641, activation: .preserveForeground) }
        let pid: pid_t = 641
        let receiver = NSAppleEventDescriptor(processIdentifier: pid)
        let event = try parsed.event(command, arguments, to: pid, activation: .preserveForeground)
        let address = event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        expectNoDifference(event.eventClass, 0x6D69_7363)
        expectNoDifference(event.eventID, 0x646F_7363)
        expectNoDifference(address?.descriptorType, receiver.descriptorType)
        expectNoDifference(address?.data, receiver.data)
        expectNoDifference(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, "sample source")
        expectNoDifference(event.paramDescriptor(forKeyword: 0x7372_6320)?.stringValue, "fixture document")
    }
}
