internal import CustomDump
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
    ([(contents, .item(list: 1, index: 0)), (chapter, .cell(table: 0, rows: 2...4, columns: 7...9))], contents, [0, 1, 2], [])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct RecognizedDocumentTests {
    @Test(arguments: branches) private func aListRepeatingAnOpenBranchStaysClosedBetweenItsSiblings(
        path: [(content: Page, step: RecognizedDocument.List.Step)], content: Page, expanded: [Int], unexpanded: [Int]
    ) throws {
        let parts = try RecognizedDocument.List.Step.partition(
            content.lists.indices, in: content, along: path, matching: { open, list, page, candidate in open.lists[list] == page.lists.dropFirst(candidate).first },
            following: { page, step, _ in
                switch step {
                case .item(let list, _): openings[page.lists[list]]
                case .cell(_, _, let columns): columns == 7...8 ? contents : nil
                }
            })
        expectNoDifference(parts.expanded, expanded)
        expectNoDifference(parts.unexpanded, unexpanded)
    }

    @Test func eachSymbologyTakesVisionsCaseName() {
        let names: Set = [
            "appClipCode", "aztec", "codabar", "code128", "code39", "code39Checksum", "code39FullASCII", "code39FullASCIIChecksum", "code93", "code93i", "dataMatrix", "ean13", "ean8", "gs1DataBar",
            "gs1DataBarExpanded", "gs1DataBarLimited", "i2of5", "i2of5Checksum", "itf14", "microPDF417", "microQR", "msiPlessey", "pdf417", "qr", "upce"
        ]
        expectNoDifference(Set(BarcodeSymbology.allCases.map(\.wireName)), names)
    }
}
