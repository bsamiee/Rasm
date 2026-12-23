public import CoreGraphics
public import Foundation
internal import ImageIO
internal import NaturalLanguage
internal import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecognitionQuad: Encodable, Equatable, Sendable {
    public let upperLeft: CGPoint
    public let upperRight: CGPoint
    public let lowerLeft: CGPoint
    public let lowerRight: CGPoint
}

struct RecognitionGeometry: Sendable {
    let size: CGSize
    let region: NormalizedRect

    init(_ image: CGImage, orientation: CGImagePropertyOrientation?, region: NormalizedRect) {
        self.region = region
        size =
            switch orientation {
            case .left, .leftMirrored, .right, .rightMirrored: CGSize(width: image.height, height: image.width)
            default: CGSize(width: image.width, height: image.height)
            }
    }

    func quad(_ box: some QuadrilateralProviding) -> RecognitionQuad? {
        func point(_ corner: NormalizedPoint) -> CGPoint? {
            let point = corner.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
            return point.x.isFinite && point.y.isFinite ? point : nil
        }
        return switch (point(box.topLeft), point(box.topRight), point(box.bottomLeft), point(box.bottomRight)) {
        case (let upperLeft?, let upperRight?, let lowerLeft?, let lowerRight?): RecognitionQuad(upperLeft: upperLeft, upperRight: upperRight, lowerLeft: lowerLeft, lowerRight: lowerRight)
        default: nil
        }
    }

    func bounds(_ region: NormalizedRegion) -> CGRect? {
        let rect = region.boundingBox.toImageCoordinates(from: self.region, imageSize: size, origin: .upperLeft)
        return [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite) ? rect : nil
    }
}

public struct RecognizedLine: Encodable, Sendable {
    public struct Word: Encodable, Sendable {
        public let text: String
        public let quad: RecognitionQuad?
        public let confidence: Float?

        init(_ observation: RecognizedTextObservation, geometry: RecognitionGeometry) { self.init(text: observation.transcript, quad: geometry.quad(observation), confidence: observation.confidence) }

        init(text: String, quad: RecognitionQuad?, confidence: Float) {
            self.text = text
            self.quad = quad
            self.confidence = confidence.isFinite ? confidence : nil
        }
    }

    public struct Candidate: Encodable, Sendable {
        public let text: String
        public let confidence: Float?

        init(_ candidate: Vision.RecognizedText) {
            text = candidate.string
            confidence = candidate.confidence.isFinite ? candidate.confidence : nil
        }
    }

    public let text: String
    public let confidence: Float?
    public let quad: RecognitionQuad?
    public let words: [Word]
    public let alternatives: [Candidate]?
    public let languages: [String]
    public let direction: String?
    public let shouldWrapToNextLine: Bool?

    init(_ observation: RecognizedTextObservation, candidates limit: Int, geometry: RecognitionGeometry, words native: [RecognizedTextObservation] = []) {
        let candidates = observation.topCandidates(limit)
        let candidate = candidates.first
        alternatives = candidates.count > 1 ? candidates.dropFirst().map(Candidate.init) : nil
        let transcript = observation.transcript
        let score = candidate?.confidence ?? observation.confidence
        text = transcript
        confidence = score.isFinite ? score : nil
        quad = geometry.quad(observation)
        let lines = observation.boundingBox.cgRect
        let words = native.filter { word in
            let bounds = word.boundingBox.cgRect
            return lines.contains(CGPoint(x: bounds.midX, y: bounds.midY))
        }.map { Word($0, geometry: geometry) }
        self.words =
            switch (words.isEmpty, candidate) {
            case (false, _): words
            case (true, let candidate?):
                Self.tokenRanges(in: candidate.string).map { range in
                    Word(text: String(candidate.string[range]), quad: candidate.boundingBox(for: range).flatMap { geometry.quad($0) }, confidence: score)
                }
            case (true, nil): []
            }
        languages = observation.recognitionLanguages.map(\.minimalIdentifier)
        direction = observation.textDirection.map { String(describing: $0) }
        shouldWrapToNextLine = observation.shouldWrapToNextLine
    }

    private static func tokenRanges(in text: String) -> [Range<String.Index>] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        let native = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        let gaps = zip([text.startIndex] + native.map(\.upperBound), native.map(\.lowerBound) + [text.endIndex])
        let uncovered = gaps.flatMap { lower, upper in text[lower..<upper].split(whereSeparator: \.isWhitespace).map { $0.startIndex..<$0.endIndex } }
        return (native + uncovered).sorted { lhs, rhs in lhs.lowerBound < rhs.lowerBound }
    }
}

public struct RecognizedDocument: Encodable, Sendable {
    public struct Text: Encodable, Sendable {
        public let transcript: String
        public let bounds: CGRect?
        public let alignment: String?
        public let lines: [RecognizedLine]
        public let words: [RecognizedLine.Word]?

        init(_ text: DocumentObservation.Container.Text, candidates: Int, geometry: RecognitionGeometry) {
            transcript = text.transcript
            bounds = geometry.bounds(text.boundingRegion)
            alignment = text.textAlignment.map { String(describing: $0) }
            let native = text.words
            lines = text.lines.map { RecognizedLine($0, candidates: candidates, geometry: geometry, words: native ?? []) }
            words = native.map { $0.map { RecognizedLine.Word($0, geometry: geometry) } }
        }
    }

    public struct Barcode: Encodable, Sendable {
        public let symbology: String
        public let payloadText: String?
        public let payloadData: Data?
        public let quad: RecognitionQuad?

        init(_ code: BarcodeObservation, geometry: RecognitionGeometry) {
            symbology = String(describing: code.symbology)
            payloadText = code.payloadString
            payloadData = code.payloadData
            quad = geometry.quad(code)
        }
    }

    public struct Container: Encodable, Sendable {
        public struct List: Encodable, Sendable {
            public struct Item: Encodable, Sendable {
                public let marker: String
                public let markerType: String?
                public let transcript: String
                public let content: Container
            }

            public let bounds: CGRect?
            public let items: [Item]
        }

        public struct Table: Encodable, Sendable {
            public struct Cell: Encodable, Sendable {
                public let rows: ClosedRange<Int>
                public let columns: ClosedRange<Int>
                public let content: Container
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

        init(_ document: DocumentObservation.Container, geometry: RecognitionGeometry, read: (DocumentObservation.Container.Text) -> Text) {
            bounds = geometry.bounds(document.boundingRegion)
            text = read(document.text)
            title = document.title.map(read)
            paragraphs = document.paragraphs.map(read)
            barcodes = document.barcodes.map { Barcode($0, geometry: geometry) }
            lists = document.lists.map { list in
                List(
                    bounds: geometry.bounds(list.boundingRegion),
                    items: list.items.map { item in
                        List.Item(
                            marker: item.markerString, markerType: item.markerType.map { String(describing: $0) }, transcript: item.itemString,
                            content: Self(item.content, geometry: geometry, read: read))
                    })
            }
            tables = document.tables.map { table in
                let cells = Set(table.rows.joined()).sorted { lhs, rhs in (lhs.rowRange.lowerBound, lhs.columnRange.lowerBound) < (rhs.rowRange.lowerBound, rhs.columnRange.lowerBound) }
                return Table(
                    bounds: geometry.bounds(table.boundingRegion),
                    cells: cells.map { cell in Table.Cell(rows: cell.rowRange, columns: cell.columnRange, content: Self(cell.content, geometry: geometry, read: read)) })
            }
        }
    }

    public let documents: [Container]
}
