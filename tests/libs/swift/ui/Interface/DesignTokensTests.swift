internal import CasePathsCore
internal import Color
internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let identifier = "com.example.themes"
private let ink = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.1, 0.12, 0.15))
private let wide = PerceptualColor(oklch: PerceptualColor.OKLCH(lightness: 0.62, chroma: 0.25, hue: 32, alpha: 0.5))
private let mark = ColorToken(name: "note.accent", source: .fixed(AdaptiveColor(uniform: wide)), requirement: nil)
private let theme = ThemeDocument(name: "Calm", parent: UUID(), colors: [.dark: [.surface: ink]], seeds: [.accent: ink], metrics: MetricsOverride(radii: [.card: 4]))

private func tokens(_ json: String) throws -> DesignTokens { try JSONDecoder().decode(DesignTokens.self, from: Data(json.utf8)) }

private func exported() throws -> DesignTokens { try theme.resolve { id in id == theme.parent ? ThemeDocument(name: "Parent", id: id) : nil }.designTokens(identifier: identifier) }

// --- [TESTS] ---------------------------------------------------------------------------

struct DesignTokensTests {

    // --- [FORMAT]

    @Test(arguments: [("link", 4), ("alias", 4), ("pointer", 4), ("brand.$root", 4), ("wide.size", 9), ("wide.gap", 2)]) func aReferenceReadsAsTheValueItEndsAt(path: String, expected: Int128) throws {
        let read = try tokens(
            #"""
            {"$type":"number","base":{"size":{"$value":4},"gap":{"$value":2}},"alias":{"$value":"{base.size}"},"link":{"$value":"{alias}"},"pointer":{"$ref":"#/base/size/$value"},
             "brand":{"$root":{"$value":"{link}"},"soft":{"$value":1}},"wide":{"$extends":"{base}","size":{"$value":9}}}
            """#)
        expectNoDifference(read[path], DesignTokens.Token(type: "number", value: .integer(expected)))
    }

    @Test func referencesInACircleEndWithoutAValue() throws {
        let read = try tokens(#"{"a":{"$value":"{b}"},"b":{"$value":"{a}"},"c":{"$extends":"{d}","own":{"$value":1}},"d":{"$extends":"{c}"}}"#)
        expectNoDifference(read["a"], nil)
        expectNoDifference(read["d.own"]?.value, .integer(1))
    }

    @Test func aThemeNamesEveryTokenOfACircle() throws {
        let read = try tokens(##"{"a":{"$value":"{b}"},"b":{"$value":"{c}"},"c":{"$value":"{a}"},"dark":{"surface":{"$type":"color","$value":"#102030"}}}"##)
        let error = #expect(throws: CodingError.self) { try ThemeDocument(read, name: "Circle", identifier: identifier) }
        let named: [String] =
            (error?[case: \.decoding]).map { (failure: DecodingError) -> [String] in
                switch failure {
                case .dataCorrupted(let context): context.debugDescription.split(separator: ": ").last?.components(separatedBy: ", ") ?? []
                default: []
                }
            } ?? []
        expectNoDifference(named, ["a", "b", "c"])
    }

    @Test func groupsThatMultiplyEachOtherAreRefused() {
        let doubling = (1...20).map { level in #""g\#(level)":{"a":{"$extends":"{g\#(level - 1)}"},"b":{"$extends":"{g\#(level - 1)}"}}"# }.joined(separator: ",")
        #expect(throws: DecodingError.self) { try tokens(#"{"g0":{"x":{"$value":1}},\#(doubling)}"#) }
    }

    @Test func aTokenBesideItsVariantsReadsBackWhereItStood() throws {
        let written = DesignTokens(tokens: ["accent": .init(type: "color", value: .string("{ink}")), "accent.hover": .init(value: .integer(2)), "ink": .init(value: .string("#102030"))])
        let read = try JSONDecoder().decode(DesignTokens.self, from: JSONEncoder().encode(written))
        expectNoDifference(read.tokens, ["accent.$root": .init(type: "color", value: .string("{ink}")), "accent.hover": .init(value: .integer(2)), "ink": .init(value: .string("#102030"))])
    }

    // --- [THEMES]

    @Test func anExportedThemeComesBackAsItWas() throws {
        let read = try JSONDecoder().decode(DesignTokens.self, from: JSONEncoder().encode(exported()))
        expectNoDifference(try ThemeDocument(read, name: "Import", identifier: identifier), try JSONDecoder().decode(ThemeDocument.self, from: theme.encoded()))
    }

    @Test func aColorChangedInAnotherToolIsTheOneThatChanges() throws {
        var edited = try exported()
        edited.tokens["light.accent"] = DesignTokens.Token(type: "color", value: .object(["colorSpace": .string("srgb"), "components": .array([.integer(1), .number(0.5), .string("none")])]))
        let read = try ThemeDocument(edited, name: "Import", identifier: identifier)
        let accent = try #require(read.colors[.light]?[.accent])
        #expect(accent.deltaE(to: PerceptualColor(gamut: .sRGB, encoded: SIMD3(1, 0.5, 0))) < 1e-6)
        expectNoDifference(read.colors.mapValues { layer in Set(layer.keys) }, [.dark: [.surface], .light: [.accent]])
        expectNoDifference([read.id, read.parent], [theme.id, theme.parent])
    }

    @Test(.temporaryFolder) func aPaletteOfAnotherToolOpensAsAThemeNamedForItsFile() throws {
        let file = try TemporaryFolder.current.url.appending(component: "Brand.tokens.json")
        try Data(##"{"color":{"accent":{"$value":"#ff8000"},"spacing":{"$value":4}},"dark":{"canvas":{"$value":{"hex":"#101010"}}},"accent":{"hover":{"$value":"#ffffff"}}}"##.utf8).write(to: file)
        let read = try ThemeDocument(contentsOf: file)
        expectNoDifference(read.name, "Brand")
        expectNoDifference(read.colors, [.all: [.accent: try #require(PerceptualColor(hex: "#ff8000"))], .dark: [.canvas: try #require(PerceptualColor(hex: "#101010"))]])
        try Data(#"{"spacing":{"$value":4}}"#.utf8).write(to: file)
        let refused = #expect(throws: InterfaceError.self) { try ThemeDocument(contentsOf: file) }
        expectNoDifference(refused?[case: \.decoding]?.0, file)
    }

    @Test func aColorAnAppDeclaresIsExportedAndTakesItsEditByName() throws {
        let paper = ThemeDocument(name: "Paper", tokens: [.dark: ["note.paper": ink]])
        var edited = try paper.resolve { _ in nil }.designTokens(tokens: [mark], identifier: identifier)
        expectNoDifference(
            Set(edited.tokens.keys.filter { path in path.contains("note") }),
            ["light.note.accent", "dark.note.accent", "lightIncreasedContrast.note.accent", "darkIncreasedContrast.note.accent", "dark.note.paper", "darkIncreasedContrast.note.paper"])
        edited.tokens["dark.note.accent"] = DesignTokens.Token(type: "color", value: .string("#102030"))
        let read = try ThemeDocument(edited, name: "Import", identifier: identifier)
        let imported = try #require(PerceptualColor(hex: "#102030"))
        expectNoDifference(read.tokens[.dark]?["note.accent"], imported)
        expectNoDifference(read.tokens.mapValues { layer in Set(layer.keys) }, [.dark: ["note.paper", "note.accent"]])
        expectNoDifference(read.colors, [:])
    }

    // --- [CSS]

    @Test func aStyleSheetStatesEachAppearanceAloneAndKeepsWideColors() throws {
        let document = ThemeDocument(name: "Wide", colors: [.lightIncreasedContrast: [.shadow: wide]])
        let sheet = try document.resolve { _ in nil }.css(tokens: [mark], selector: ".app") { name in "--app-\(name)" }
        let rules = sheet.split(separator: "@media ")
        expectNoDifference(rules.count, 4)
        expectNoDifference(
            rules.dropFirst().compactMap { rule in rule.split(separator: " {").first.map { query in String(query) } },
            ["(prefers-color-scheme: dark)", "(prefers-color-scheme: light) and (prefers-contrast: more)", "(prefers-color-scheme: dark) and (prefers-contrast: more)"])
        expectNoDifference(rules.map { rule in rule.contains("--app-note.accent: oklch(0.62 0.25 32 / 0.5);") }, [true, true, true, true])
        expectNoDifference(rules.map { rule in rule.contains("--app-shadow: oklch(0.62 0.25 32 / 0.5);") }, [false, false, true, false])
    }
}
