internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing
internal import Vision

@testable internal import VisionRecognition

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Page: Equatable { let lists: [String] }

private let (contents, chapter) = (Page(lists: ["preface", "chapters", "index"]), Page(lists: ["sections"]))
private let openings: [String: Page] = ["chapters": chapter, "sections": contents]

private let branches: [(path: [(content: Page, step: RecognizedDocument.List.Step)], content: Page, expanded: [Int], unexpanded: [Int])] = [
    ([], contents, [0, 1, 2], []), ([(contents, .item(list: 1, index: 0))], chapter, [0], []), ([(contents, .item(list: 1, index: 0)), (chapter, .item(list: 0, index: 0))], contents, [0, 2], [1]),
    ([(contents, .item(list: 1, index: 0)), (chapter, .item(list: 0, index: 0))], Page(lists: ["preface", "plates", "index"]), [0, 1, 2], []),
    ([(contents, .item(list: 1, index: 0)), (chapter, .cell(table: 0, rows: 2...4, columns: 7...8))], contents, [0, 2], [1]),
    ([(contents, .item(list: 1, index: 0)), (chapter, .cell(table: 0, rows: 2...4, columns: 7...9))], contents, [0, 1, 2], []),
    ([(contents, .item(list: 1, index: 0)), (chapter, .cell(table: 0, rows: 2...4, columns: 7...8)), (contents, .cell(table: 1, rows: 3...4, columns: 7...8))], contents, [0, 2], [1]),
    ([(contents, .item(list: 1, index: 0)), (chapter, .cell(table: 0, rows: 2...4, columns: 7...8)), (contents, .cell(table: 1, rows: 3...5, columns: 7...8))], contents, [0, 1, 2], [])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct RecognizedDocumentTests {
    @Test func aMergedCellAppearsOnlyAtItsAnchorEvenInASlice() {
        struct Cell: Equatable {
            let name: String
            let rows: ClosedRange<Int>
            let columns: ClosedRange<Int>
        }
        let heading = Cell(name: "Heading", rows: 1...2, columns: 0...0)
        let merged = Cell(name: "Amount", rows: 2...4, columns: 7...8)
        let last = Cell(name: "Total", rows: 4...4, columns: 0...0)
        let rows = [[], [heading], [heading, merged, merged], [merged, merged], [last, merged, merged]]
        expectNoDifference(RecognizedDocument.Table.anchored(rows[2...], rowRange: \.rows, columnRange: \.columns), [[merged], [], [last]])
    }

    @Test func emptyProjectionsRemainDistinctFromUnrequestedOnes() {
        let absent = RecognizedDocument.Text(transcript: "", bounds: nil, alignment: nil, lines: [], words: nil, detectedData: nil)
        let empty = RecognizedDocument.Text(transcript: "", bounds: nil, alignment: .leading, lines: [], words: [], detectedData: [])
        expectNoDifference(try JSONValue(encoding: absent), .object(["transcript": .string(""), "lines": .array([])]))
        expectNoDifference(try JSONValue(encoding: empty), .object(["transcript": .string(""), "alignment": .string("leading"), "lines": .array([]), "words": .array([]), "detectedData": .array([])]))
    }

    @Test func aBarcodePreservesBothBinaryPayloadsWithoutText() {
        let barcode = RecognizedDocument.Barcode(
            symbology: .qr, payloadText: nil, payloadData: Data([0, 255]), supplementalPayloadText: nil, supplementalPayloadData: Data([1, 2]), supplementalCompositeType: .linked,
            isGS1DataCarrier: true, isColorInverted: false, quad: nil, confidence: nil)
        expectNoDifference(
            try JSONValue(encoding: barcode),
            .object([
                "symbology": .string("qr"), "payloadData": .string("AP8="), "supplementalPayloadData": .string("AQI="), "supplementalCompositeType": .string("linked"), "isGS1DataCarrier": .bool(true),
                "isColorInverted": .bool(false)
            ]))
    }

    @Test(arguments: branches) private func aListRepeatingAnOpenBranchStaysClosedBetweenItsSiblings(
        path: [(content: Page, step: RecognizedDocument.List.Step)], content: Page, expanded: [Int], unexpanded: [Int]
    ) throws {
        let parts = try RecognizedDocument.List.Step.partition(
            content.lists.indices, in: content, along: path, matching: { open, list, page, candidate in open.lists[list] == page.lists.dropFirst(candidate).first },
            following: { page, step, _ in
                switch step {
                case .item(let list, _): openings[page.lists[list]]
                case .cell(let table, let rows, let columns): columns == 7...8 && rows == (table == 0 ? 2...4 : 3...4) ? contents : nil
                }
            })
        expectNoDifference(parts.expanded, expanded)
        expectNoDifference(parts.unexpanded, unexpanded)
    }

    @Test func aClosedBranchEncodesItsSiblingsAndThePositionOfTheRepeat() throws(any Error) {
        let text = RecognizedDocument.Text(transcript: "chapters", bounds: nil, alignment: nil, lines: [], words: nil, detectedData: nil)
        func page(_ lists: [RecognizedDocument.List], closed: [Int]? = nil) -> RecognizedDocument {
            RecognizedDocument(bounds: nil, text: text, title: nil, paragraphs: [], barcodes: [], lists: lists, unexpandedListIndices: closed, tables: [])
        }
        func list(_ title: String, _ content: RecognizedDocument) -> RecognizedDocument.List { .init(bounds: nil, items: [.init(marker: "-", markerType: nil, transcript: title, content: content)]) }
        let repeated = page([list("preface", page([])), list("index", page([]))], closed: [1])
        let encoded = try JSONValue(encoding: page([list("chapters", repeated)]))
        let child = encoded["lists"]?.array?.first?["items"]?.array?.first?["content"]
        expectNoDifference(child?["unexpandedListIndices"], .array([.integer(1)]))
        expectNoDifference(child?["lists"]?.array?.compactMap { $0["items"]?.array?.first?["transcript"]?.string }, ["preface", "index"])
        #expect(encoded["unexpandedListIndices"] == nil)
    }

    @Test func eachSymbologyTakesVisionsCaseName() {
        let names: Set = [
            "appClipCode", "aztec", "codabar", "code128", "code39", "code39Checksum", "code39FullASCII", "code39FullASCIIChecksum", "code93", "code93i", "dataMatrix", "ean13", "ean8", "gs1DataBar",
            "gs1DataBarExpanded", "gs1DataBarLimited", "i2of5", "i2of5Checksum", "itf14", "microPDF417", "microQR", "msiPlessey", "pdf417", "qr", "upce"
        ]
        expectNoDifference(Set(BarcodeSymbology.allCases.map(\.wireName)), names)
    }
}
