internal import Algorithms
public import CoreGraphics
public import DataDetection
public import Foundation
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecognizedDocument: Encodable, Sendable {
    public struct Text: Encodable, Sendable {
        public struct DetectedData: Encodable, Sendable {
            public let text: String?
            public let details: DataDetector.Match.SemanticDetails
            public let bounds: CGRect?
        }

        public let transcript: String
        public let bounds: CGRect?
        public let alignment: DocumentObservation.Container.Text.Alignment?
        public let lines: [RecognizedLine]
        public let words: [RecognizedLine.Word]?
        public let detectedData: [DetectedData]?
    }

    public struct Barcode: Encodable, Sendable {
        public let symbology: BarcodeSymbology
        public let payloadText: String?
        public let payloadData: Data?
        public let supplementalPayloadText: String?
        public let supplementalPayloadData: Data?
        public let isGS1DataCarrier: Bool
        public let isColorInverted: Bool
        public let quad: RecognitionQuad?
    }

    public struct List: Encodable, Sendable {
        public struct Item: Encodable, Sendable {
            public let marker: String
            public let markerType: DocumentObservation.Container.List.Marker?
            public let transcript: String
            public let content: RecognizedDocument
        }

        public let bounds: CGRect?
        public let items: [Item]
    }

    public struct Table: Encodable, Sendable {
        public struct Cell: Encodable, Sendable {
            public let rows: ClosedRange<Int>
            public let columns: ClosedRange<Int>
            public let content: RecognizedDocument
        }

        public let bounds: CGRect?
        public let cells: [Cell]
    }

    public let bounds: CGRect?
    public let text: Text
    public let title: Text?
    public let paragraphs: [Text]
    public let barcodes: [Barcode]
    public let lists: [List]
    public let tables: [Table]
}

extension RecognizedDocument {
    init(_ document: DocumentObservation.Container, candidates: Int, detectsData: Bool, in space: ImageSpace) {
        func read(_ text: DocumentObservation.Container.Text) -> Text {
            let transcript = text.transcript
            let matches: [Text.DetectedData]? = detectsData
                ? text.detectedData.map { found in
                    let match = found.match
                    return Text.DetectedData(text: match.range.map { String(transcript[$0]) }, details: match.details, bounds: space.bounds(found))
                } : nil
            return Text(
                transcript: transcript, bounds: space.bounds(text), alignment: text.textAlignment,
                lines: text.lines.map { RecognizedLine($0, candidates: candidates, in: space) }, words: text.words?.map { RecognizedLine.Word($0, in: space) }, detectedData: matches)
        }
        func nested(_ content: DocumentObservation.Container) -> Self { Self(content, candidates: candidates, detectsData: detectsData, in: space) }
        self.init(
            bounds: space.bounds(document), text: read(document.text), title: document.title.map(read), paragraphs: document.paragraphs.map(read),
            barcodes: document.barcodes.map { code in
                Barcode(
                    symbology: code.symbology, payloadText: code.payloadString, payloadData: code.payloadData, supplementalPayloadText: code.supplementalPayloadString,
                    supplementalPayloadData: code.supplementalPayloadData, isGS1DataCarrier: code.isGS1DataCarrier, isColorInverted: code.isColorInverted, quad: space.quad(code))
            },
            lists: document.lists.map { list in
                List(
                    bounds: space.bounds(list),
                    items: list.items.map { item in
                        List.Item(marker: item.markerString, markerType: item.markerType, transcript: item.itemString, content: nested(item.content))
                    })
            },
            tables: document.tables.map { table in
                Table(
                    bounds: space.bounds(table),
                    cells: table.cellRows.joined().map { cell in Table.Cell(rows: cell.rowRange, columns: cell.columnRange, content: nested(cell.content)) })
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DocumentObservation.Container.Table {
    package var cellRows: [[Cell]] {
        rows.enumerated().map { index, row in row.filter { $0.rowRange.lowerBound == index }.uniqued(on: \.columnRange) }
    }
}

extension KeyedEncodingContainer {
    package mutating func encode(_ symbology: BarcodeSymbology, forKey key: Key) throws(any Error) { try encode(String(describing: symbology), forKey: key) }

    fileprivate mutating func encodeIfPresent(_ alignment: DocumentObservation.Container.Text.Alignment?, forKey key: Key) throws(any Error) {
        try encodeIfPresent(alignment.map { String(describing: $0) }, forKey: key)
    }

    fileprivate mutating func encodeIfPresent(_ marker: DocumentObservation.Container.List.Marker?, forKey key: Key) throws(any Error) {
        try encodeIfPresent(marker.map { String(describing: $0) }, forKey: key)
    }
}
