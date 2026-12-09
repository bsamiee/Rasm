import CoreGraphics
import Encoding
import Foundation
import OrderedCollections
import Vision

import struct os.OSAllocatedUnfairLock

// --- [MODELS] --------------------------------------------------------------------------

struct RecognizedDocument: Encodable, Sendable {
    // --- [WIRE]

    enum Block: Encodable, Sendable {
        private enum CodingKeys: CodingKey {
            case lines, items, cells
        }

        case title(lines: [Line])
        case paragraph(lines: [Line])
        case list(items: [[Line]])
        case table(cells: [Cell])

        func encode(to encoder: any Encoder) throws {
            switch self {
                case .title(let lines):
                    var fields = try encoder.encodeTag("title", keyedBy: CodingKeys.self)
                    try fields.encode(lines, forKey: .lines)
                case .paragraph(let lines):
                    var fields = try encoder.encodeTag("paragraph", keyedBy: CodingKeys.self)
                    try fields.encode(lines, forKey: .lines)
                case .list(let items):
                    var fields = try encoder.encodeTag("list", keyedBy: CodingKeys.self)
                    try fields.encode(items, forKey: .items)
                case .table(let cells):
                    var fields = try encoder.encodeTag("table", keyedBy: CodingKeys.self)
                    try fields.encode(cells, forKey: .cells)
            }
        }
    }

    struct Quad: Encodable, Sendable {
        let upperLeft: CGPoint
        let upperRight: CGPoint
        let lowerLeft: CGPoint
        let lowerRight: CGPoint
    }

    struct Word: Encodable, Sendable {
        let text: String
        let quad: Quad
    }

    struct Line: Encodable, Sendable {
        let words: [Word]
        let confidence: Float
    }

    struct Cell: Encodable, Sendable {
        let rows: ClosedRange<Int>
        let columns: ClosedRange<Int>
        let bounds: CGRect
        let lines: [Line]
    }

    let blocks: [Block]

    // --- [READING]

    private struct Options: Decodable {
        let languages: [String]
        let words: [String]
    }

    private enum Owner: Hashable {
        case title(Int)
        case paragraph(Int)
        case list(Int)
        case table(Int)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

struct DocumentRecognitionFailure: ModuleError, Equatable {
    enum Reason: Equatable, Sendable {
        case malformed(NSError)
        case unsupported(supported: [String])
        case vision(NSError)
    }

    let subject: String
    let reason: Reason

    var errorUserInfo: [String: Any] {
        switch reason {
            case .malformed(let error), .vision(let error): [NSUnderlyingErrorKey: error]
            case .unsupported: [:]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizedDocument {
    init(recognizing image: CGImage, options: Data) async throws(DocumentRecognitionFailure) {
        let decoded: Options
        do { decoded = try JSONDecoder().decode(Options.self, from: options) } catch {
            throw DocumentRecognitionFailure(subject: "recognition options", reason: .malformed(error as NSError))
        }
        let languages = RecognizeDocumentsRequest.recognitionLanguages(for: decoded.languages.map(Locale.Language.init(identifier:)))
        guard languages.unmatched.isEmpty else {
            let unmatched: [String] = languages.unmatched.map(\.minimalIdentifier)
            throw DocumentRecognitionFailure(subject: unmatched.formatted(.list(type: .and)), reason: .unsupported(supported: RecognizeDocumentsRequest.supported.map(\.minimalIdentifier)))
        }
        let size = CGSize(width: image.width, height: image.height)
        let documents: [DocumentObservation]
        do { documents = try await RecognizeDocumentsRequest(languages: languages.matched, words: decoded.words, candidates: 1, barcodes: false).perform(on: image) } catch {
            throw DocumentRecognitionFailure(subject: "\(image.width)x\(image.height) image", reason: .vision(error as NSError))
        }
        self.init(blocks: documents.flatMap { observation in Self.blocks(of: observation.document, in: size) })
    }

    private static func blocks(of document: DocumentObservation.Container, in size: CGSize) -> [Block] {
        let lines = { (held: [RecognizedTextObservation]) -> [Line] in held.compactMap { line in Line(line, in: size) } }
        let regions: [(owner: Owner, texts: [DocumentObservation.Container.Text])] =
            document.lists.indices.map { index in (Owner.list(index), document.lists[index].items.map(\.content.text)) }
            + document.tables.indices.map { index in (Owner.table(index), document.tables[index].rows.joined().map(\.content.text)) }
        let owned: [RecognizedTextObservation: Owner] = Dictionary(
            regions.flatMap { region in region.texts.flatMap { text in (text.words ?? []).map { word in (word, region.owner) } } },
            uniquingKeysWith: { first, _ in first },
        )
        let order: OrderedSet<Owner> = OrderedSet(
            document.paragraphs.indices.map { index in
                let words: [RecognizedTextObservation] = document.paragraphs[index].words ?? []
                return words.lazy.compactMap { word in owned[word] }.first ?? (document.title?.words == words ? .title(index) : .paragraph(index))
            }
        )
        .union(document.lists.indices.map(Owner.list) + document.tables.indices.map(Owner.table))
        return order.map { owner in
            switch owner {
                case .title(let index): .title(lines: lines(document.paragraphs[index].lines))
                case .paragraph(let index): .paragraph(lines: lines(document.paragraphs[index].lines))
                case .list(let index): .list(items: document.lists[index].items.map { item in lines(item.content.text.lines) })
                case .table(let index):
                    .table(
                        cells: OrderedSet(document.tables[index].rows.joined()).map { cell in
                            Cell(
                                rows: cell.rowRange,
                                columns: cell.columnRange,
                                bounds: cell.content.boundingRegion.boundingBox.toImageCoordinates(size, origin: .upperLeft),
                                lines: lines(cell.content.text.lines),
                            )
                        }
                    )
            }
        }
    }
}

extension RecognizedDocument.Quad {
    init(_ box: some QuadrilateralProviding, in size: CGSize) {
        self.init(
            upperLeft: box.topLeft.toImageCoordinates(size, origin: .upperLeft),
            upperRight: box.topRight.toImageCoordinates(size, origin: .upperLeft),
            lowerLeft: box.bottomLeft.toImageCoordinates(size, origin: .upperLeft),
            lowerRight: box.bottomRight.toImageCoordinates(size, origin: .upperLeft),
        )
    }
}

extension RecognizedDocument.Line {
    init?(_ line: RecognizedTextObservation, in size: CGSize) {
        guard let candidate = line.topCandidates(1).first else { return nil }
        let words: [RecognizedDocument.Word] = candidate.string.ranges(of: /\S+/).compactMap { range in
            candidate.boundingBox(for: range).map { box in RecognizedDocument.Word(text: String(candidate.string[range]), quad: RecognizedDocument.Quad(box, in: size)) }
        }
        guard !words.isEmpty else { return nil }
        self.init(words: words, confidence: candidate.confidence)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_recognize_document)
public func recognizeDocument(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    let picture: CGImage = unsafe Unmanaged<CGImage>.fromOpaque(image).takeUnretainedValue()
    let request = unsafe Data(bytes: options, count: strlen(options))
    let answer = OSAllocatedUnfairLock<Data?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    Task {
        let outcome: Result<RecognizedDocument, DocumentRecognitionFailure> = await Result { () async throws(DocumentRecognitionFailure) -> RecognizedDocument in
            try await RecognizedDocument(recognizing: picture, options: request)
        }
        let encoded: Data? = try? JSONEncoder().encode(FiniteFloatEncoder(EncodedResult(outcome)))
        answer.withLock { held in held = encoded }
        done.signal()
    }
    done.wait()
    return unsafe answer.withLock { held in held }.map { data in unsafe Unmanaged.passRetained(String(decoding: data, as: UTF8.self) as CFString).toOpaque() }
}
