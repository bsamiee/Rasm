internal import Algorithms
public import CoreGraphics
public import DataDetection
public import Foundation
public import ImageIO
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
        public let supplementalCompositeType: BarcodeObservation.CompositeType?
        public let isGS1DataCarrier: Bool
        public let isColorInverted: Bool
        public let quad: RecognitionQuad?
        public let confidence: Float?
    }

    public struct List: Encodable, Sendable {
        public struct Item: Encodable, Sendable {
            public let marker: String
            public let markerType: DocumentObservation.Container.List.Marker?
            public let transcript: String
            public let content: RecognizedDocument
        }

        enum Step: Equatable, Sendable {
            case item(list: Int, index: Int)
            case cell(table: Int, rows: ClosedRange<Int>, columns: ClosedRange<Int>)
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
    public let unexpandedListIndices: [Int]?
    public let tables: [Table]
}

extension RecognizedDocument.List.Step {
    static func partition<Content>(
        _ indices: Range<Int>, in content: Content, along path: [(content: Content, step: Self)], matching: (Content, Int, Content, Int) throws(any Error) -> Bool,
        following: (Content, Self, Content) throws(any Error) -> Content?
    ) throws(any Error) -> (expanded: [Int], unexpanded: [Int]) {
        func child(after position: Int) -> Content { position + 1 < path.endIndex ? path[position + 1].content : content }
        func recurs(_ incoming: Int, item: Int, since start: Int) throws(any Error) -> Bool {
            let first = try following(content, .item(list: incoming, index: item), child(after: start))
            let end = try path.indices[(start + 1)...].reduce(first) { (cursor: Content?, position: Int) throws(any Error) -> Content? in
                let (open, step) = path[position]
                return try cursor.flatMap { (cursor: Content) throws(any Error) -> Content? in
                    try Task.checkCancellation()
                    return switch step {
                    case .item(let list, _) where try !matching(open, list, cursor, list): nil
                    case .item, .cell: try following(cursor, step, child(after: position))
                    }
                }
            }
            return try end.map { try matching(content, incoming, $0, incoming) } ?? false
        }
        let (expanded, unexpanded) = try indices.partitioned { incoming in
            try path.indices.reversed().contains { position in
                switch path[position].step {
                case .item(let list, let item): try matching(path[position].content, list, content, incoming) && recurs(incoming, item: item, since: position)
                case .cell: false
                }
            }
        }
        return (expanded, unexpanded)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeDocumentsRequest {
    @concurrent public func documents(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil, detectsData: Bool = true) async throws(RecognitionError) -> [RecognizedDocument] {
        var request = self
        request.textRecognitionOptions.maximumCandidateCount = RecognizedTextObservation.candidateCount(textRecognitionOptions.maximumCandidateCount)
        return try await source.perform(request, orientation: orientation).documents(detectsData: detectsData)
    }
}

extension RecognitionSource.Output where Request == RecognizeDocumentsRequest {
    @concurrent public func documents(detectsData: Bool = true) async throws(RecognitionError) -> [RecognizedDocument] {
        try project(candidates: request.textRecognitionOptions.maximumCandidateCount, detectsData: detectsData) { observation, projection in try projection.document(observation.document) }
    }
}

extension RecognizedDocument.Table {
    static func anchored<Element>(_ rows: ArraySlice<[Element]>, rowRange: KeyPath<Element, ClosedRange<Int>>, columnRange: KeyPath<Element, ClosedRange<Int>>) -> [[Element]] {
        rows.indices.map { index in rows[index].filter { $0[keyPath: rowRange].lowerBound == index }.uniqued { $0[keyPath: columnRange] } }
    }
}

extension DocumentObservation.Container.Table { package var cellRows: [[Cell]] { RecognizedDocument.Table.anchored(rows[...], rowRange: \.rowRange, columnRange: \.columnRange) } }

extension TextProjection {

    // --- [ASSEMBLY]

    func document(_ container: DocumentObservation.Container) throws(any Error) -> RecognizedDocument {
        var path: [(content: Branch, step: RecognizedDocument.List.Step)] = []
        return try document(container, along: &path)
    }

    private func document(_ container: DocumentObservation.Container, along path: inout [(content: Branch, step: RecognizedDocument.List.Step)]) throws(any Error) -> RecognizedDocument {
        try Task.checkCancellation()
        let branch = Branch(container)
        let indices = branch.lists.indices
        let partition = try path.isEmpty ? nil : RecognizedDocument.List.Step.partition(indices, in: branch, along: path, matching: Branch.matches, following: Branch.follow)
        func nested(_ child: DocumentObservation.Container, _ step: RecognizedDocument.List.Step) throws(any Error) -> RecognizedDocument {
            switch step {
            case .cell where path.isEmpty: return try document(child, along: &path)
            case .item, .cell:
                path.append((branch, step))
                defer { path.removeLast() }
                return try document(child, along: &path)
            }
        }
        let tables = try container.tables.enumerated().map { index, table in
            try RecognizedDocument.Table(
                bounds: space.bounds(table),
                cells: table.cellRows.joined().map { cell in
                    let (rows, columns) = (cell.rowRange, cell.columnRange)
                    return try RecognizedDocument.Table.Cell(rows: rows, columns: columns, content: nested(cell.content, .cell(table: index, rows: rows, columns: columns)))
                })
        }
        func project(_ index: Int) throws(any Error) -> RecognizedDocument.List {
            let list = branch.lists[index]
            return try RecognizedDocument.List(
                bounds: space.bounds(list),
                items: list.items.enumerated().map { offset, item in
                    try RecognizedDocument.List.Item(
                        marker: item.markerString, markerType: item.markerType, transcript: item.itemString, content: nested(item.content, .item(list: index, index: offset)))
                })
        }
        let lists = try partition?.expanded.map(project) ?? indices.map(project)
        let unexpanded = partition?.unexpanded ?? []
        return try RecognizedDocument(
            bounds: space.bounds(container), text: text(container.text), title: container.title.map(text), paragraphs: container.paragraphs.map(text),
            barcodes: container.barcodes.map { code in
                RecognizedDocument.Barcode(
                    symbology: code.symbology, payloadText: code.payloadString, payloadData: code.payloadData, supplementalPayloadText: code.supplementalPayloadString,
                    supplementalPayloadData: code.supplementalPayloadData, supplementalCompositeType: code.supplementalCompositeType, isGS1DataCarrier: code.isGS1DataCarrier,
                    isColorInverted: code.isColorInverted, quad: space.quad(code), confidence: code.confidence.finite)
            }, lists: lists, unexpandedListIndices: unexpanded.isEmpty ? nil : unexpanded, tables: tables)
    }

    private func text(_ observed: DocumentObservation.Container.Text) throws(any Error) -> RecognizedDocument.Text {
        let transcript = observed.transcript
        let lines = try observed.lines.map { line in try RecognizedLine(line, by: self) }
        try Task.checkCancellation()
        let matches = detectsData ? observed.detectedData : nil
        return RecognizedDocument.Text(
            transcript: transcript, bounds: space.bounds(observed), alignment: observed.textAlignment, lines: lines, words: observed.words?.map { RecognizedLine.Word($0, in: space) },
            detectedData: matches?.map { found in
                RecognizedDocument.Text.DetectedData(text: found.match.range.map { String(transcript[$0]) }, details: found.match.details, bounds: space.bounds(found))
            })
    }

    // --- [RECURRENCE]

    private struct Branch {
        let container: DocumentObservation.Container
        let lists: [DocumentObservation.Container.List]

        init(_ container: DocumentObservation.Container) { (self.container, lists) = (container, container.lists) }

        static func matches(_ open: Self, _ list: Int, _ branch: Self, _ candidate: Int) throws(any Error) -> Bool {
            try Task.checkCancellation()
            let known = open.lists[list]
            return try branch.lists.dropFirst(candidate).first.map { incoming in
                try polygon(known, incoming)
                    && equal(known.items, incoming.items) { left, right in
                        try Task.checkCancellation()
                        return try left.markerType == right.markerType && left.markerString.utf8.elementsEqual(right.markerString.utf8) && left.itemString.utf8.elementsEqual(right.itemString.utf8)
                            && content(left.content, right.content)
                    }
            } ?? false
        }

        static func follow(_ branch: Self, _ step: RecognizedDocument.List.Step, to child: Self) throws(any Error) -> Self? {
            try Task.checkCancellation()
            return switch step {
            case .item(let list, let index): branch.lists.dropFirst(list).first?.items.dropFirst(index).first.map { Self($0.content) }
            case .cell(_, let rows, _) where rows.lowerBound < 0: nil
            case .cell(let table, let rows, let columns):
                try branch.container.tables.dropFirst(table).first?.rows.dropFirst(rows.lowerBound).first?.first { $0.rowRange.lowerBound == rows.lowerBound && $0.columnRange == columns }.flatMap {
                    cell in
                    let next = cell.content
                    return try cell.rowRange == rows && content(next, child.container) ? Self(next) : nil
                }
            }
        }

        private static func content(_ a: DocumentObservation.Container, _ b: DocumentObservation.Container) throws(any Error) -> Bool {
            try polygon(a, b) && text(a.text, b.text) && optional(a.title, b.title, by: text) && equal(a.paragraphs, b.paragraphs, by: text) && equal(a.barcodes, b.barcodes, by: barcode)
                && equal(a.lists, b.lists, by: polygon) && equal(a.tables, b.tables, by: polygon)
        }

        private static func text(_ a: DocumentObservation.Container.Text, _ b: DocumentObservation.Container.Text) throws(any Error) -> Bool {
            try Task.checkCancellation()
            return try a.transcript.utf8.elementsEqual(b.transcript.utf8) && a.textAlignment == b.textAlignment && polygon(a, b) && equal(a.lines, b.lines, by: reading)
                && optional(a.words, b.words) { left, right in try equal(left, right, by: reading) }
        }

        private static func reading(_ a: RecognizedTextObservation, _ b: RecognizedTextObservation) throws(any Error) -> Bool {
            try Task.checkCancellation()
            return a.transcript.utf8.elementsEqual(b.transcript.utf8) && corners(a, b) && same(a.confidence, b.confidence) && a.recognitionLanguages == b.recognitionLanguages
                && a.textDirection == b.textDirection && a.isTitle == b.isTitle && a.shouldWrapToNextLine == b.shouldWrapToNextLine
        }

        private static func barcode(_ a: BarcodeObservation, _ b: BarcodeObservation) throws(any Error) -> Bool {
            try Task.checkCancellation()
            func spelling(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
            return a.symbology == b.symbology && optional(a.payloadString, b.payloadString, by: spelling) && a.payloadData == b.payloadData
                && optional(a.supplementalPayloadString, b.supplementalPayloadString, by: spelling) && a.supplementalPayloadData == b.supplementalPayloadData
                && a.supplementalCompositeType == b.supplementalCompositeType && a.isGS1DataCarrier == b.isGS1DataCarrier && a.isColorInverted == b.isColorInverted && corners(a, b)
                && same(a.confidence, b.confidence)
        }

        private static func optional<Value, Failure: Error>(_ a: Value?, _ b: Value?, by matches: (Value, Value) throws(Failure) -> Bool) throws(Failure) -> Bool {
            switch (a, b) {
            case (let a?, let b?): try matches(a, b)
            case (nil, nil): true
            default: false
            }
        }

        private static func equal<Value>(_ a: [Value], _ b: [Value], by matches: (Value, Value) throws(any Error) -> Bool) throws(any Error) -> Bool {
            try a.count == b.count && a.elementsEqual(b, by: matches)
        }

        private static func polygon<Value: BoundingRegionProviding>(_ a: Value, _ b: Value) -> Bool {
            a.boundingRegion.normalizedPoints.elementsEqual(b.boundingRegion.normalizedPoints) { left, right in same(left.x, right.x) && same(left.y, right.y) }
        }

        private static func corners<Value: QuadrilateralProviding>(_ a: Value, _ b: Value) -> Bool {
            func point(_ left: NormalizedPoint, _ right: NormalizedPoint) -> Bool { same(left.x, right.x) && same(left.y, right.y) }
            return point(a.topLeft, b.topLeft) && point(a.topRight, b.topRight) && point(a.bottomLeft, b.bottomLeft) && point(a.bottomRight, b.bottomRight)
        }

        private static func same<Value: FloatingPoint>(_ a: Value, _ b: Value) -> Bool { a == b || (a.isNaN && b.isNaN) }
    }
}

// --- [ENCODING] ------------------------------------------------------------------------

extension RecognizedDocument.Text {
    public func encode(to encoder: any Encoder) throws(any Error) {
        enum CodingKeys: CodingKey {
            case transcript
            case bounds
            case alignment
            case lines
            case words
            case detectedData
        }
        let name = alignment.map { alignment in
            switch alignment {
            case .center: "center"
            case .leading: "leading"
            case .trailing: "trailing"
            @unknown default: String(describing: alignment)
            }
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(transcript, forKey: .transcript)
        try fields.encodeIfPresent(bounds, forKey: .bounds)
        try fields.encodeIfPresent(name, forKey: .alignment)
        try fields.encode(lines, forKey: .lines)
        try fields.encodeIfPresent(words, forKey: .words)
        try fields.encodeIfPresent(detectedData, forKey: .detectedData)
    }
}

extension RecognizedDocument.List.Item {
    public func encode(to encoder: any Encoder) throws(any Error) {
        enum CodingKeys: CodingKey {
            case marker
            case markerType
            case transcript
            case content
        }
        let name = markerType.map { type in
            switch type {
            case .bullet: "bullet"
            case .hyphen: "hyphen"
            case .lowercaseLatin: "lowercaseLatin"
            case .uppercaseLatin: "uppercaseLatin"
            case .decimal: "decimal"
            case .decorativeDecimal: "decorativeDecimal"
            case .compositeDecimal: "compositeDecimal"
            @unknown default: String(describing: type)
            }
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(marker, forKey: .marker)
        try fields.encodeIfPresent(name, forKey: .markerType)
        try fields.encode(transcript, forKey: .transcript)
        try fields.encode(content, forKey: .content)
    }
}

extension RecognizedDocument.Barcode {
    public func encode(to encoder: any Encoder) throws(any Error) {
        enum CodingKeys: CodingKey {
            case symbology
            case payloadText
            case payloadData
            case supplementalPayloadText
            case supplementalPayloadData
            case supplementalCompositeType
            case isGS1DataCarrier
            case isColorInverted
            case quad
            case confidence
        }
        let composite = supplementalCompositeType.map { type in
            switch type {
            case .gs1TypeA: "gs1TypeA"
            case .gs1TypeB: "gs1TypeB"
            case .gs1TypeC: "gs1TypeC"
            case .linked: "linked"
            @unknown default: String(describing: type)
            }
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(symbology.wireName, forKey: .symbology)
        try fields.encodeIfPresent(payloadText, forKey: .payloadText)
        try fields.encodeIfPresent(payloadData, forKey: .payloadData)
        try fields.encodeIfPresent(supplementalPayloadText, forKey: .supplementalPayloadText)
        try fields.encodeIfPresent(supplementalPayloadData, forKey: .supplementalPayloadData)
        try fields.encodeIfPresent(composite, forKey: .supplementalCompositeType)
        try fields.encode(isGS1DataCarrier, forKey: .isGS1DataCarrier)
        try fields.encode(isColorInverted, forKey: .isColorInverted)
        try fields.encodeIfPresent(quad, forKey: .quad)
        try fields.encodeIfPresent(confidence, forKey: .confidence)
    }
}

extension BarcodeSymbology {
    package var wireName: String {
        switch self {
        case .aztec: "aztec"
        case .code39: "code39"
        case .code39Checksum: "code39Checksum"
        case .code39FullASCII: "code39FullASCII"
        case .code39FullASCIIChecksum: "code39FullASCIIChecksum"
        case .code93: "code93"
        case .code93i: "code93i"
        case .code128: "code128"
        case .dataMatrix: "dataMatrix"
        case .ean8: "ean8"
        case .ean13: "ean13"
        case .i2of5: "i2of5"
        case .i2of5Checksum: "i2of5Checksum"
        case .itf14: "itf14"
        case .pdf417: "pdf417"
        case .qr: "qr"
        case .upce: "upce"
        case .codabar: "codabar"
        case .gs1DataBar: "gs1DataBar"
        case .gs1DataBarExpanded: "gs1DataBarExpanded"
        case .gs1DataBarLimited: "gs1DataBarLimited"
        case .microPDF417: "microPDF417"
        case .microQR: "microQR"
        case .msiPlessey: "msiPlessey"
        @unknown default: String(describing: self)
        }
    }
}
