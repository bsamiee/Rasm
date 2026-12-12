import Algorithms
import CasePaths
import Concurrency
import CoreGraphics
import Encoding
import Errors
package import Foundation
import OrderedCollections
package import Vision

// --- [TYPES] ---------------------------------------------------------------------------

protocol RecognitionRequest: ImageProcessingRequest {
    associatedtype Level: Decodable
    associatedtype Outcome: Encodable, Sendable

    static var supported: [Locale.Language] { get }

    init(_ options: RecognitionOptions<Level>, languages: [Locale.Language])

    static func outcome(of observations: Result, in size: CGSize) -> Outcome
}

// --- [MODELS] --------------------------------------------------------------------------

struct RecognitionOptions<Level: Decodable>: Decodable {
    let languages: [String]
    let words: [String]
    let level: Level?
}

struct RecognizedDocument: Encodable, Sendable {
    // --- [WIRE]

    @TaggedEncodable enum Block: Sendable {
        case title(lines: [Line])
        case paragraph(lines: [Line])
        case list(items: [[Line]])
        case table(cells: [Cell])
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
        let text: String
        let confidence: Float
        let quad: Quad
        let words: [Word]
    }

    struct Cell: Encodable, Sendable {
        let rows: ClosedRange<Int>
        let columns: ClosedRange<Int>
        let bounds: CGRect
        let lines: [Line]
    }

    let blocks: [Block]

    // --- [READING]

    private enum Owner: Hashable {
        case paragraph(Int)
        case region(Int)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognitionRequest {
    static func recognize(_ image: CGImage, options: RecognitionOptions<Level>) async throws(DomainError<DarwinExportsReason>) -> Outcome {
        let languages: [Locale.Language] =
            switch matchRecognitionLanguages(options.languages.map(Locale.Language.init(identifier:)), against: supported) {
            case (let matched, []): matched
            case (_, let unmatched): throw .init(subject: unmatched.map(\.minimalIdentifier).formatted(.list(type: .and)), reason: .unsupported(supported: supported.map(\.minimalIdentifier)))
            }
        let observations: Self.Result = try await DomainError<DarwinExportsReason>.catching(subject: "\(image.width)x\(image.height) image", as: { (error: any Error) in .vision(error as NSError) }) {
            try await Self(options, languages: languages).perform(on: image)
        }
        return outcome(of: observations, in: CGSize(width: image.width, height: image.height))
    }

    static func export(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
        let (picture, json) = unsafe (Unmanaged<CGImage>.fromOpaque(image).takeUnretainedValue(), Data(bytes: options, count: strlen(options)))
        let outcome = BlockingSlot<Swift.Result<Outcome, DomainError<DarwinExportsReason>>>.wait { deliver in
            Task.detached {
                deliver(
                    await Swift.Result { () async throws(DomainError<DarwinExportsReason>) -> Outcome in
                        let decoded: RecognitionOptions<Level> = try DomainError<DarwinExportsReason>.catching(
                            subject: "recognition options", as: { (error: any Error) in .malformed(error as NSError) }
                        ) { try JSONDecoder().decode(RecognitionOptions<Level>.self, from: json) }
                        return try await recognize(picture, options: decoded)
                    })
            }
        }
        let encoder = JSONEncoder()
        let encode = { (outcome: Swift.Result<Outcome, DomainError<DarwinExportsReason>>) -> Swift.Result<Data, DomainError<DarwinExportsReason>> in
            Swift.Result { () throws(DomainError<DarwinExportsReason>) -> Data in
                try DomainError<DarwinExportsReason>.catching(subject: "\(Outcome.self)", as: { (error: any Error) in .encoding(error as NSError) }) {
                    try encoder.encode(FiniteFloatEncoder(EncodedResult(outcome)))
                }
            }
        }
        return unsafe encode(outcome).flatMapError { error in encode(.failure(error)) }[case: \.success].map { json in
            unsafe Unmanaged.passRetained(String(decoding: json, as: UTF8.self) as CFString).toOpaque()
        }
    }
}

extension RecognizeDocumentsRequest: RecognitionRequest {
    // --- [LANGUAGES]

    static let supported: [Locale.Language] = Self().supportedRecognitionLanguages

    package static func recognitionLanguages(for requested: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
        matchRecognitionLanguages(requested, against: supported)
    }

    // --- [REQUEST]

    package init(languages: [Locale.Language], words: [String], candidates: Int, barcodes: Bool) {
        self.init()
        textRecognitionOptions.recognitionLanguages = languages.isEmpty ? textRecognitionOptions.recognitionLanguages : languages
        textRecognitionOptions.minimumTextHeightFraction = 0
        textRecognitionOptions.customWords = words
        textRecognitionOptions.maximumCandidateCount = candidates
        barcodeDetectionOptions.enabled = barcodes
    }

    init(_ options: RecognitionOptions<Never>, languages: [Locale.Language]) { self.init(languages: languages, words: options.words, candidates: 1, barcodes: false) }

    // --- [OUTCOME]

    static func outcome(of observations: [DocumentObservation], in size: CGSize) -> RecognizedDocument { RecognizedDocument(observations, in: size) }
}

extension RecognizeTextRequest: RecognitionRequest {
    // --- [LEVEL]

    enum Level: String, Decodable {
        case accurate = "Accurate"
        case fast = "Fast"

        var recognitionLevel: RecognitionLevel {
            switch self {
            case .accurate: .accurate
            case .fast: .fast
            }
        }
    }

    // --- [LANGUAGES]

    static let supported: [Locale.Language] = Self().supportedRecognitionLanguages

    // --- [REQUEST]

    init(languages: [Locale.Language], words: [String], level: RecognitionLevel?) {
        self.init()
        recognitionLevel = level ?? recognitionLevel
        automaticallyDetectsLanguage = languages.isEmpty
        recognitionLanguages = languages.isEmpty ? recognitionLanguages : languages
        customWords = words
    }

    init(_ options: RecognitionOptions<Level>, languages: [Locale.Language]) { self.init(languages: languages, words: options.words, level: options.level?.recognitionLevel) }

    // --- [OUTCOME]

    static func outcome(of observations: [RecognizedTextObservation], in size: CGSize) -> [RecognizedDocument.Line] {
        observations.compactMap { observation in RecognizedDocument.line(observation, in: size) }
    }
}

extension RecognizedDocument {
    fileprivate init(_ observations: [DocumentObservation], in size: CGSize) {
        let lines = { (held: [RecognizedTextObservation]) -> [Line] in held.compactMap { line in Self.line(line, in: size) }.filter { line in !line.words.isEmpty } }
        self.init(
            blocks: observations.map(\.document).flatMap { (document: DocumentObservation.Container) -> [Block] in
                let regions: [(block: Block, words: [RecognizedTextObservation])] =
                    document.lists.map { (list: DocumentObservation.Container.List) -> (block: Block, words: [RecognizedTextObservation]) in
                        (.list(items: list.items.map { item in lines(item.content.text.lines) }), list.items.flatMap { item in item.content.text.words ?? [] })
                    }
                    + document.tables.map { (table: DocumentObservation.Container.Table) -> (block: Block, words: [RecognizedTextObservation]) in
                        let cells = OrderedSet(table.rows.joined())
                        let block: Block = .table(
                            cells: cells.map { cell in
                                Cell(
                                    rows: cell.rowRange, columns: cell.columnRange, bounds: cell.content.boundingRegion.boundingBox.toImageCoordinates(size, origin: .upperLeft),
                                    lines: lines(cell.content.text.lines))
                            })
                        return (block, cells.flatMap { cell in cell.content.text.words ?? [] })
                    }
                let claims: [RecognizedTextObservation: Int] = Dictionary(regions.indexed().flatMap { index, region in region.words.map { word in (word, index) } }, uniquingKeysWith: min)
                let order: OrderedSet<Owner> = OrderedSet(
                    document.paragraphs.indexed().map { index, paragraph in paragraph.words?.firstNonNil { word in claims[word] }.map(Owner.region) ?? .paragraph(index) }
                ).union(regions.indices.map(Owner.region))
                return order.map { owner in
                    switch owner {
                    case .paragraph(let index): (document.title?.words == document.paragraphs[index].words ?? [] ? Block.title : Block.paragraph)(lines(document.paragraphs[index].lines))
                    case .region(let index): regions[index].block
                    }
                }
            })
    }

    fileprivate static func line(_ observation: RecognizedTextObservation, in size: CGSize) -> Line? {
        observation.topCandidates(1).first.map { candidate in
            Line(
                text: candidate.string, confidence: candidate.confidence, quad: Quad(observation, in: size),
                words: candidate.string.split(whereSeparator: \.isWhitespace).compactMap { word in
                    candidate.boundingBox(for: word.startIndex..<word.endIndex).map { box in Word(text: String(word), quad: Quad(box, in: size)) }
                })
        }
    }
}

extension RecognizedDocument.Quad {
    fileprivate init(_ box: some QuadrilateralProviding, in size: CGSize) {
        let place = { (point: NormalizedPoint) -> CGPoint in point.toImageCoordinates(size, origin: .upperLeft) }
        self.init(upperLeft: place(box.topLeft), upperRight: place(box.topRight), lowerLeft: place(box.bottomLeft), lowerRight: place(box.bottomRight))
    }
}

private func matchRecognitionLanguages(_ requested: [Locale.Language], against supported: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
    let identifiers: [String] = supported.map(\.minimalIdentifier)
    let resolved: [(requested: Locale.Language, matched: Locale.Language?)] = requested.map { language in
        let preferred: Locale.Language? = Bundle.preferredLocalizations(from: identifiers, forPreferences: [language.minimalIdentifier]).first.flatMap(identifiers.firstIndex(of:)).map { index in
            supported[index]
        }
        return (language, preferred.flatMap { found in found.languageCode == language.languageCode ? found : nil })
    }
    return (resolved.compactMap(\.matched), resolved.compactMap { item in item.matched == nil ? item.requested : nil })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_recognize_document) public func recognizeDocument(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    unsafe RecognizeDocumentsRequest.export(image, options)
}

@c(rasm_recognize_text) public func recognizeText(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? { unsafe RecognizeTextRequest.export(image, options) }
