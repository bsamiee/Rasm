internal import Algorithms
public import CoreGraphics
public import DataDetection
public import Foundation
public import ImageIO
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecognizedDocument: Encodable, Hashable, Sendable {
    public struct Text: Encodable, Hashable, Sendable {
        public struct DetectedData: Encodable, Hashable, Sendable {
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

    public struct Barcode: Encodable, Hashable, Sendable {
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

    public struct List: Encodable, Hashable, Sendable {
        public struct Item: Encodable, Hashable, Sendable {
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

    public struct Table: Encodable, Hashable, Sendable {
        public struct Cell: Encodable, Hashable, Sendable {
            public let rows: ClosedRange<Int>
            public let columns: ClosedRange<Int>
            public let content: RecognizedDocument
        }

        public let bounds: CGRect?
        public let cells: [Cell]

        public func cell(row: Int, col: Int) -> Cell? { cells.first { $0.rows.contains(row) && $0.columns.contains(col) } }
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
            let end = try path.indices[(start + 1)...].reduce(first) { cursor, position -> Content? in
                try cursor.flatMap { current -> Content? in
                    let (open, step) = path[position]
                    return switch step {
                    case .item(let list, _) where try !matching(open, list, current, list): nil
                    case .item, .cell: try following(current, step, child(after: position))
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

extension RecognizedDocument.Table {
    static func anchored<Element>(_ rows: ArraySlice<[Element]>, rowRange: KeyPath<Element, ClosedRange<Int>>, columnRange: KeyPath<Element, ClosedRange<Int>>) -> [[Element]] {
        rows.indexed().map { index, row in Array(anchors(in: row, at: index, rowRange: rowRange, columnRange: columnRange)) }
    }

    fileprivate static func anchors<Element>(in row: [Element], at index: Int, rowRange: KeyPath<Element, ClosedRange<Int>>, columnRange: KeyPath<Element, ClosedRange<Int>>) -> some Sequence<Element>
    { row.lazy.filter { $0[keyPath: rowRange].lowerBound == index }.uniqued { $0[keyPath: columnRange] } }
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
        let projection = TextProjection(in: imageSpace, candidates: request.textRecognitionOptions.maximumCandidateCount)
        return try project { try projection.document($0.document, detectsData: detectsData) }
    }
}

extension DocumentObservation.Container.Table {
    public var cellRows: [[Cell]] { RecognizedDocument.Table.anchored(rows[...], rowRange: \.rowRange, columnRange: \.columnRange) }

    public func cell(at point: CGPoint, in space: ImageSpace) -> Cell? {
        space.normalizedPoint(point).flatMap { location in anchors.first { $0.content.boundingRegion.normalizedPath.contains(location.cgPoint) } }
    }

    fileprivate var anchors: some Sequence<Cell> {
        rows.indexed().lazy.flatMap { index, row in RecognizedDocument.Table.anchors(in: row, at: index, rowRange: \.rowRange, columnRange: \.columnRange) }
    }
}

extension DocumentObservation.Container.Text {
    public func dataDetectorMatches(
        _ types: DataDetector.MatchType = .all, options: DataDetector.Options = .init(), in space: ImageSpace
    ) -> some AsyncSequence<(match: DataDetector.Match, polygon: [CGPoint]?), Never> {
        transcript.dataDetectorMatches(types, options: options).map { match in (match: match, polygon: match.range.flatMap(self.boundingRegion(for:)).flatMap(space.polygon)) }
    }
}

extension DetectBarcodesRequest {
    @concurrent public func barcodes(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil) async throws(RecognitionError) -> [RecognizedDocument.Barcode] {
        try await source.perform(self, orientation: orientation).barcodes()
    }
}

extension RecognitionSource.Output where Request == DetectBarcodesRequest {
    @concurrent public func barcodes() async throws(RecognitionError) -> [RecognizedDocument.Barcode] { try project(imageSpace.barcode) }
}

extension ImageSpace {
    fileprivate func barcode(_ code: BarcodeObservation) throws(any Error) -> RecognizedDocument.Barcode {
        try Task.checkCancellation()
        return RecognizedDocument.Barcode(
            symbology: code.symbology, payloadText: code.payloadString, payloadData: code.payloadData, supplementalPayloadText: code.supplementalPayloadString,
            supplementalPayloadData: code.supplementalPayloadData, supplementalCompositeType: code.supplementalCompositeType, isGS1DataCarrier: code.isGS1DataCarrier,
            isColorInverted: code.isColorInverted, quad: quad(code), confidence: code.confidence.finite)
    }
}

extension TextProjection {
    fileprivate func document(_ root: DocumentObservation.Container, detectsData: Bool) throws(any Error) -> RecognizedDocument {
        var lines: [UUID: RecognizedLine] = [:]
        func cachedLine(_ observation: RecognizedTextObservation) throws(any Error) -> RecognizedLine {
            let id = observation.uuid
            switch lines[id] {
            case let value?:
                try Task.checkCancellation()
                return value
            case nil:
                let value = try line(observation)
                lines[id] = value
                return value
            }
        }

        func text(_ observed: DocumentObservation.Container.Text) throws(any Error) -> RecognizedDocument.Text {
            try Task.checkCancellation()
            let transcript = observed.transcript
            let readings = try observed.lines.map(cachedLine)
            try Task.checkCancellation()
            let words = try observed.words?.map { word in
                try Task.checkCancellation()
                return RecognizedLine.Word(text: word.transcript, quad: space.quad(word), confidence: word.confidence.finite)
            }
            try Task.checkCancellation()
            return try RecognizedDocument.Text(
                transcript: transcript, bounds: space.bounds(observed), alignment: observed.textAlignment, lines: readings, words: words,
                detectedData: detectsData
                    ? observed.detectedData.map { found in
                        try Task.checkCancellation()
                        let match = found.match
                        return RecognizedDocument.Text.DetectedData(text: match.range.map { String(transcript[$0]) }, details: match.details, bounds: space.bounds(found))
                    } : nil)
        }

        var path: [(content: Branch, step: RecognizedDocument.List.Step)] = []
        func read(_ container: DocumentObservation.Container) throws(any Error) -> RecognizedDocument {
            try Task.checkCancellation()
            let branch = Branch(container)
            let indices = branch.lists.indices
            let partition = try path.isEmpty || indices.isEmpty ? nil : RecognizedDocument.List.Step.partition(indices, in: branch, along: path, matching: Branch.matches, following: Branch.follow)
            func nested(_ child: DocumentObservation.Container, _ step: RecognizedDocument.List.Step) throws(any Error) -> RecognizedDocument {
                path.append((branch, step))
                defer { path.removeLast() }
                return try read(child)
            }
            func list(_ index: Int) throws(any Error) -> RecognizedDocument.List {
                try Task.checkCancellation()
                let list = branch.lists[index]
                return try RecognizedDocument.List(
                    bounds: space.bounds(list),
                    items: list.items.indexed().map { offset, item in
                        try RecognizedDocument.List.Item(
                            marker: item.markerString, markerType: item.markerType, transcript: item.itemString, content: nested(item.content, .item(list: index, index: offset)))
                    })
            }
            let tables = try container.tables.indexed().map { index, table in
                try Task.checkCancellation()
                return try RecognizedDocument.Table(
                    bounds: space.bounds(table),
                    cells: table.anchors.map { cell in
                        let (rows, columns) = (cell.rowRange, cell.columnRange)
                        let content = try path.isEmpty ? read(cell.content) : nested(cell.content, .cell(table: index, rows: rows, columns: columns))
                        return RecognizedDocument.Table.Cell(rows: rows, columns: columns, content: content)
                    })
            }
            let lists = try partition?.expanded.map(list) ?? indices.map(list)
            let unexpanded = partition?.unexpanded ?? []
            return try RecognizedDocument(
                bounds: space.bounds(container), text: text(container.text), title: container.title.map(text), paragraphs: container.paragraphs.map(text),
                barcodes: container.barcodes.map(space.barcode), lists: lists, unexpandedListIndices: unexpanded.isEmpty ? nil : unexpanded, tables: tables)
        }
        return try read(root)
    }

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
                        try left.markerType == right.markerType && spelling(left.markerString, right.markerString) && spelling(left.itemString, right.itemString)
                            && content(left.content, right.content)
                    }
            } ?? false
        }

        static func follow(_ branch: Self, _ step: RecognizedDocument.List.Step, to child: Self) throws(any Error) -> Self? {
            try Task.checkCancellation()
            return switch step {
            case .item(let list, let index): branch.lists.dropFirst(list).first?.items.dropFirst(index).first.map { Self($0.content) }
            case .cell(let table, let rows, let columns):
                try branch.container.tables.dropFirst(table).first?.rows.dropFirst(rows.lowerBound).first?.first { cell in
                    try Task.checkCancellation()
                    return cell.rowRange.lowerBound == rows.lowerBound && cell.columnRange == columns
                }.flatMap { cell in
                    lazy var next = cell.content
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
            return try a.textAlignment == b.textAlignment && spelling(a.transcript, b.transcript) && polygon(a, b) && equal(a.lines, b.lines, by: reading)
                && optional(a.words, b.words) { left, right in try equal(left, right, by: reading) }
        }

        private static func reading(_ a: RecognizedTextObservation, _ b: RecognizedTextObservation) -> Bool {
            same(a.confidence, b.confidence) && a.textDirection == b.textDirection && a.isTitle == b.isTitle && a.shouldWrapToNextLine == b.shouldWrapToNextLine && corners(a, b)
                && spelling(a.transcript, b.transcript) && a.recognitionLanguages == b.recognitionLanguages
        }

        private static func barcode(_ a: BarcodeObservation, _ b: BarcodeObservation) -> Bool {
            a.symbology == b.symbology && a.supplementalCompositeType == b.supplementalCompositeType && a.isGS1DataCarrier == b.isGS1DataCarrier && a.isColorInverted == b.isColorInverted
                && same(a.confidence, b.confidence) && corners(a, b) && optional(a.payloadString, b.payloadString, by: spelling) && a.payloadData == b.payloadData
                && optional(a.supplementalPayloadString, b.supplementalPayloadString, by: spelling) && a.supplementalPayloadData == b.supplementalPayloadData
        }

        private static func spelling(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

        private static func optional<Value, Failure: Error>(_ a: Value?, _ b: Value?, by matches: (Value, Value) throws(Failure) -> Bool) throws(Failure) -> Bool {
            switch (a, b) {
            case (let a?, let b?): try matches(a, b)
            case (nil, nil): true
            default: false
            }
        }

        private static func equal<Value>(_ a: [Value], _ b: [Value], by matches: (Value, Value) throws(any Error) -> Bool) throws(any Error) -> Bool {
            try a.count == b.count
                && a.elementsEqual(b) { left, right in
                    try Task.checkCancellation()
                    return try matches(left, right)
                }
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

extension KeyedEncodingContainer {
    fileprivate mutating func encodeIfPresent(_ alignment: DocumentObservation.Container.Text.Alignment?, forKey key: Key) throws(any Error) {
        try encodeIfPresent(
            alignment.map { value in
                switch value {
                case .center: "center"
                case .leading: "leading"
                case .trailing: "trailing"
                @unknown default: String(describing: value)
                }
            }, forKey: key)
    }

    fileprivate mutating func encodeIfPresent(_ marker: DocumentObservation.Container.List.Marker?, forKey key: Key) throws(any Error) {
        try encodeIfPresent(
            marker.map { value in
                switch value {
                case .bullet: "bullet"
                case .hyphen: "hyphen"
                case .lowercaseLatin: "lowercaseLatin"
                case .uppercaseLatin: "uppercaseLatin"
                case .decimal: "decimal"
                case .decorativeDecimal: "decorativeDecimal"
                case .compositeDecimal: "compositeDecimal"
                @unknown default: String(describing: value)
                }
            }, forKey: key)
    }

    fileprivate mutating func encodeIfPresent(_ type: BarcodeObservation.CompositeType?, forKey key: Key) throws(any Error) {
        try encodeIfPresent(
            type.map { value in
                switch value {
                case .gs1TypeA: "gs1TypeA"
                case .gs1TypeB: "gs1TypeB"
                case .gs1TypeC: "gs1TypeC"
                case .linked: "linked"
                @unknown default: String(describing: value)
                }
            }, forKey: key)
    }

    package mutating func encode(_ symbology: BarcodeSymbology, forKey key: Key) throws(any Error) { try encode(symbology.wireName, forKey: key) }
}

extension BarcodeSymbology {
    public var wireName: String {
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
