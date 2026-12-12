import Algorithms
import Concurrency
import CoreGraphics
import Encoding
import Errors
package import Foundation
import OrderedCollections
package import Vision

// --- [MODELS] --------------------------------------------------------------------------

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

    fileprivate struct Options: Decodable {
        enum Level: String, Decodable {
            case accurate = "Accurate"
            case fast = "Fast"
        }

        let languages: [String]
        let words: [String]
        let level: Level?
    }

    private enum Owner: Hashable {
        case paragraph(Int)
        case region(Int)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension RecognizeTextRequest {
    static let supported: [Locale.Language] = Self().supportedRecognitionLanguages

    fileprivate init(languages: [Locale.Language], words: [String], level: RecognizedDocument.Options.Level?) {
        self.init()
        recognitionLevel =
            switch level {
            case .accurate: .accurate
            case .fast: .fast
            case nil: recognitionLevel
            }
        automaticallyDetectsLanguage = languages.isEmpty
        recognitionLanguages = languages.isEmpty ? recognitionLanguages : languages
        customWords = words
    }
}

extension RecognizeDocumentsRequest {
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

private func recognize<Request: ImageProcessingRequest, Outcome: Encodable & Sendable>(
    _ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>, supported: [Locale.Language], _ request: @escaping @Sendable (RecognizedDocument.Options, [Locale.Language]) -> Request,
    outcome: @escaping @Sendable (Request.Result, CGSize) -> Outcome
) -> UnsafeMutableRawPointer? {
    let (picture, json) = unsafe (Unmanaged<CGImage>.fromOpaque(image).takeUnretainedValue(), Data(bytes: options, count: strlen(options)))
    let slot = BlockingSlot<Result<Outcome, DomainError<DarwinExportsReason>>>()
    Task.detached {
        slot.deliver(
            await Result { () async throws(DomainError<DarwinExportsReason>) -> Outcome in
                let decoded = try DomainError<DarwinExportsReason>.catching(subject: "recognition options", as: { (error: any Error) in .malformed(error as NSError) }) {
                    try JSONDecoder().decode(RecognizedDocument.Options.self, from: json)
                }
                let languages: [Locale.Language] =
                    switch matchRecognitionLanguages(decoded.languages.map(Locale.Language.init(identifier:)), against: supported) {
                    case (let matched, []): matched
                    case (_, let unmatched): throw .init(subject: unmatched.map(\.minimalIdentifier).formatted(.list(type: .and)), reason: .unsupported(supported: supported.map(\.minimalIdentifier)))
                    }
                let observations: Request.Result = try await DomainError<DarwinExportsReason>.catching(
                    subject: "\(picture.width)x\(picture.height) image", as: { (error: any Error) in .vision(error as NSError) }
                ) { try await request(decoded, languages).perform(on: picture) }
                return outcome(observations, CGSize(width: picture.width, height: picture.height))
            })
    }
    let encoder = JSONEncoder()
    return unsafe [slot.wait(), .failure(.init(subject: "\(Outcome.self)", reason: .encoding))].lazy.compactMap { outcome in try? encoder.encode(FiniteFloatEncoder(EncodedResult(outcome))) }.first.map
    { json in unsafe Unmanaged.passRetained(String(decoding: json, as: UTF8.self) as CFString).toOpaque() }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_recognize_document) public func recognizeDocument(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    unsafe recognize(image, options, supported: RecognizeDocumentsRequest.supported) { options, languages in
        RecognizeDocumentsRequest(languages: languages, words: options.words, candidates: 1, barcodes: false)
    } outcome: { observations, size in
        RecognizedDocument(observations, in: size)
    }
}

@c(rasm_recognize_text) public func recognizeText(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    unsafe recognize(image, options, supported: RecognizeTextRequest.supported) { options, languages in
        RecognizeTextRequest(languages: languages, words: options.words, level: options.level)
    } outcome: { observations, size in
        observations.compactMap { observation in RecognizedDocument.line(observation, in: size) }
    }
}
