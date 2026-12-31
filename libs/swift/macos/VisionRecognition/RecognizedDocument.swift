internal import Algorithms
public import CoreGraphics
public import DataDetection
public import Foundation
public import ImageIO
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

package protocol NamedCase: Encodable {}

extension NamedCase { package var wireName: String { String(describing: self) } }

public struct RecognizedDocument: Encodable, Equatable, Sendable {
    public struct Text: Encodable, Equatable, Sendable {
        public struct DetectedData: Encodable, Equatable, Sendable {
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

    public struct Barcode: Encodable, Equatable, Sendable {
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

    public struct List: Encodable, Equatable, Sendable {
        public struct Item: Encodable, Equatable, Sendable {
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

    public struct Table: Encodable, Equatable, Sendable {
        public struct Cell: Encodable, Equatable, Sendable {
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
        let children = path.dropFirst().map(\.content) + [content]
        func recurs(_ incoming: Int, since start: Int) throws(any Error) -> Bool {
            let end = try path.indices[start...].reduce(Optional(content)) { (cursor: Content?, position: Int) throws(any Error) -> Content? in
                try Task.checkCancellation()
                let (open, step) = path[position]
                return try cursor.flatMap { (cursor: Content) throws(any Error) -> Content? in
                    switch step {
                    case .item(let list, let index):
                        let candidate = position == start ? incoming : list
                        return try matching(open, list, cursor, candidate) ? following(cursor, .item(list: candidate, index: index), children[position]) : nil
                    case .cell: return try position == start ? nil : following(cursor, step, children[position])
                    }
                }
            }
            return try end.map { try matching(content, incoming, $0, incoming) } ?? false
        }
        let (expanded, unexpanded) = try indices.partitioned { incoming in try path.indices.reversed().contains { try recurs(incoming, since: $0) } }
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

extension DocumentObservation.Container.Table { package var cellRows: [[Cell]] { rows.enumerated().map { index, row in row.filter { $0.rowRange.lowerBound == index }.uniqued(on: \.columnRange) } } }

extension TextProjection {

    // --- [ASSEMBLY]

    func document(_ container: DocumentObservation.Container, along path: [(content: DocumentObservation.Container, step: RecognizedDocument.List.Step)] = []) throws(any Error) -> RecognizedDocument {
        try Task.checkCancellation()
        let lists = container.lists
        let (expanded, unexpanded) = try RecognizedDocument.List.Step.partition(lists.indices, in: container, along: path, matching: matches, following: follow)
        func nested(_ child: DocumentObservation.Container, _ step: RecognizedDocument.List.Step) throws(any Error) -> RecognizedDocument { try document(child, along: path + [(container, step)]) }
        let tables = try container.tables.enumerated().map { index, table in
            try RecognizedDocument.Table(
                bounds: space.bounds(table),
                cells: table.cellRows.joined().map { cell in
                    let (rows, columns) = (cell.rowRange, cell.columnRange)
                    return try RecognizedDocument.Table.Cell(rows: rows, columns: columns, content: nested(cell.content, .cell(table: index, rows: rows, columns: columns)))
                })
        }
        return try contents(
            of: container, lists: expanded.map { index in try list(lists[index]) { item, child in try nested(child, .item(list: index, index: item)) } },
            unexpandedListIndices: unexpanded.isEmpty ? nil : unexpanded, tables: tables)
    }

    private func contents(
        of container: DocumentObservation.Container, lists: [RecognizedDocument.List], unexpandedListIndices: [Int]? = nil, tables: [RecognizedDocument.Table]
    ) throws(any Error) -> RecognizedDocument {
        try RecognizedDocument(
            bounds: space.bounds(container), text: text(container.text), title: container.title.map(text), paragraphs: container.paragraphs.map(text),
            barcodes: container.barcodes.map { code in
                RecognizedDocument.Barcode(
                    symbology: code.symbology, payloadText: code.payloadString, payloadData: code.payloadData, supplementalPayloadText: code.supplementalPayloadString,
                    supplementalPayloadData: code.supplementalPayloadData, supplementalCompositeType: code.supplementalCompositeType, isGS1DataCarrier: code.isGS1DataCarrier,
                    isColorInverted: code.isColorInverted, quad: space.quad(code), confidence: code.confidence.finite)
            }, lists: lists, unexpandedListIndices: unexpandedListIndices, tables: tables)
    }

    private func list(_ list: DocumentObservation.Container.List, content: (Int, DocumentObservation.Container) throws(any Error) -> RecognizedDocument) throws(any Error) -> RecognizedDocument.List {
        try RecognizedDocument.List(
            bounds: space.bounds(list),
            items: list.items.enumerated().map { index, item in
                try RecognizedDocument.List.Item(marker: item.markerString, markerType: item.markerType, transcript: item.itemString, content: content(index, item.content))
            })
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

    private func outline(_ container: DocumentObservation.Container) throws(any Error) -> RecognizedDocument {
        try Self(space: space, candidates: 0, detectsData: false, tokenizer: tokenizer).contents(
            of: container, lists: container.lists.map { RecognizedDocument.List(bounds: space.bounds($0), items: []) },
            tables: container.tables.map { RecognizedDocument.Table(bounds: space.bounds($0), cells: []) })
    }

    private func matches(_ open: DocumentObservation.Container, _ list: Int, _ container: DocumentObservation.Container, _ candidate: Int) throws(any Error) -> Bool {
        let known = open.lists[list]
        return try container.lists.dropFirst(candidate).first.map { incoming in
            try space.bounds(known) == space.bounds(incoming) && self.list(known) { _, child in try outline(child) } == self.list(incoming) { _, child in try outline(child) }
        } ?? false
    }

    private func follow(_ container: DocumentObservation.Container, _ step: RecognizedDocument.List.Step, to child: DocumentObservation.Container) throws(any Error) -> DocumentObservation.Container? {
        switch step {
        case .item(let list, let index): return container.lists.dropFirst(list).first?.items.dropFirst(index).first?.content
        case .cell(let table, let rows, let columns):
            let cell = container.tables.dropFirst(table).first?.cell(row: rows.lowerBound, col: columns.lowerBound)
            return try cell.flatMap { cell in try cell.rowRange == rows && cell.columnRange == columns && outline(cell.content) == outline(child) ? cell.content : nil }
        }
    }
}

extension BarcodeObservation.CompositeType: NamedCase {}
extension BarcodeSymbology: NamedCase {}
extension DocumentObservation.Container.List.Marker: NamedCase {}
extension DocumentObservation.Container.Text.Alignment: NamedCase {}

extension KeyedEncodingContainer {
    mutating func encode(_ value: some NamedCase, forKey key: Key) throws(any Error) { try encode(value.wireName, forKey: key) }
    mutating func encodeIfPresent(_ value: (some NamedCase)?, forKey key: Key) throws(any Error) { try encodeIfPresent(value?.wireName, forKey: key) }
}
