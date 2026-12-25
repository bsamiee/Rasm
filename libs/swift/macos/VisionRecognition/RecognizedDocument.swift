public import CoreGraphics
public import DataDetection
public import Foundation
internal import Vision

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
        public let alignment: String?
        public let lines: [RecognizedLine]
        public let words: [RecognizedLine.Word]?
        public let detectedData: [DetectedData]
    }

    public struct Barcode: Encodable, Sendable {
        public let symbology: String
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
            public let markerType: String?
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

extension RecognizedDocument.Text {
    fileprivate init(_ text: DocumentObservation.Container.Text, candidates: Int, in space: ImageSpace) {
        let (transcript, words) = (text.transcript, text.words)
        self.init(
            transcript: transcript, bounds: space.bounds(text), alignment: text.textAlignment.map { alignment in String(describing: alignment) },
            lines: text.lines.map { line in RecognizedLine(line, candidates: candidates, in: space, words: words ?? []) },
            words: words.map { words in words.map { word in RecognizedLine.Word(word, in: space) } },
            detectedData: text.detectedData.map { found in DetectedData(text: found.match.range.map { range in String(transcript[range]) }, details: found.match.details, bounds: space.bounds(found)) }
        )
    }
}

extension RecognizedDocument {
    init(_ document: DocumentObservation.Container, candidates: Int, in space: ImageSpace) {
        let read = { (text: DocumentObservation.Container.Text) in Text(text, candidates: candidates, in: space) }
        let nested = { (content: DocumentObservation.Container) in Self(content, candidates: candidates, in: space) }
        self.init(
            bounds: space.bounds(document), text: read(document.text), title: document.title.map(read), paragraphs: document.paragraphs.map(read),
            barcodes: document.barcodes.map { code in
                Barcode(
                    symbology: String(describing: code.symbology), payloadText: code.payloadString, payloadData: code.payloadData, supplementalPayloadText: code.supplementalPayloadString,
                    supplementalPayloadData: code.supplementalPayloadData, isGS1DataCarrier: code.isGS1DataCarrier, isColorInverted: code.isColorInverted, quad: space.quad(code))
            },
            lists: document.lists.map { list in
                List(
                    bounds: space.bounds(list),
                    items: list.items.map { item in
                        List.Item(marker: item.markerString, markerType: item.markerType.map { marker in String(describing: marker) }, transcript: item.itemString, content: nested(item.content))
                    })
            },
            tables: document.tables.map { table in
                Table(
                    bounds: space.bounds(table),
                    cells: Set(table.rows.joined()).sorted { left, right in (left.rowRange.lowerBound, left.columnRange.lowerBound) < (right.rowRange.lowerBound, right.columnRange.lowerBound) }.map {
                        cell in Table.Cell(rows: cell.rowRange, columns: cell.columnRange, content: nested(cell.content))
                    })
            })
    }
}
