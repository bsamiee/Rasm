import CoreGraphics
import Encoding
import Foundation
import OrderedCollections
import Synchronization
import Vision

// --- [CONSTANTS] -----------------------------------------------------------------------

private let encodingFailureJSON = #"{"$error":{"_tag":"DarwinExportsError","subject":"DarwinExports","reason":"encoding","values":[],"message":"DarwinExports encoding"}}"#

// --- [MODELS] --------------------------------------------------------------------------

struct RecognizedDocument: Encodable, Sendable {
    // --- [WIRE]

    @TaggedEncodable
    enum Block: Sendable {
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

struct RecognizedTextLine: Encodable, Sendable {
    private struct Options: Decodable {
        enum Level: String, Decodable, Sendable {
            case accurate = "Accurate"
            case fast = "Fast"

            var recognitionLevel: VNRequestTextRecognitionLevel {
                switch self {
                    case .accurate: .accurate
                    case .fast: .fast
                }
            }
        }

        let languages: [String]
        let words: [String]
        let level: Level
    }

    let text: String
    let confidence: Float
    let quad: RecognizedDocument.Quad
    let words: [RecognizedDocument.Word]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizedDocument {
    init(recognizing image: CGImage, options: Data) async throws(DarwinExportsError) {
        let decoded: Options = try decodeOptions(Options.self, from: options)
        let matched: [Locale.Language] = try validateLanguages(decoded.languages, against: RecognizeDocumentsRequest.supported)
        let size = CGSize(width: image.width, height: image.height)
        let documents: [DocumentObservation] = try await performVision(on: image) {
            try await RecognizeDocumentsRequest(languages: matched, words: decoded.words, candidates: 1, barcodes: false).perform(on: image)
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

extension RecognizedTextLine {
    init?(_ observation: VNRecognizedTextObservation, in size: CGSize) {
        guard let candidate = observation.topCandidates(1).first else { return nil }
        self.init(
            text: candidate.string,
            confidence: candidate.confidence,
            quad: RecognizedDocument.Quad(observation, in: size),
            words: candidate.words(in: size),
        )
    }

    static func recognize(in image: CGImage, options: Data) throws(DarwinExportsError) -> [Self] {
        let decoded: Options = try decodeOptions(Options.self, from: options)
        let matched: [Locale.Language] = try validateLanguages(decoded.languages, against: RecognizeTextRequest.supported)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = decoded.level.recognitionLevel
        request.automaticallyDetectsLanguage = matched.isEmpty
        if !matched.isEmpty { request.recognitionLanguages = matched.map(\.minimalIdentifier) }
        request.customWords = decoded.words
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw DarwinExportsError(subject: "\(image.width)x\(image.height) image", reason: .vision(error as NSError))
        }
        let size = CGSize(width: image.width, height: image.height)
        return (request.results ?? []).compactMap { observation in Self(observation, in: size) }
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

    init(_ box: VNRectangleObservation, in size: CGSize) {
        self.init(
            upperLeft: NormalizedPoint(normalizedPoint: box.topLeft).toImageCoordinates(size, origin: .upperLeft),
            upperRight: NormalizedPoint(normalizedPoint: box.topRight).toImageCoordinates(size, origin: .upperLeft),
            lowerLeft: NormalizedPoint(normalizedPoint: box.bottomLeft).toImageCoordinates(size, origin: .upperLeft),
            lowerRight: NormalizedPoint(normalizedPoint: box.bottomRight).toImageCoordinates(size, origin: .upperLeft),
        )
    }
}

extension RecognizedDocument.Line {
    init?(_ line: RecognizedTextObservation, in size: CGSize) {
        guard let candidate = line.topCandidates(1).first else { return nil }
        let words: [RecognizedDocument.Word] = candidate.words(in: size)
        guard !words.isEmpty else { return nil }
        self.init(words: words, confidence: candidate.confidence)
    }
}

extension Vision.RecognizedText {
    fileprivate func words(in size: CGSize) -> [RecognizedDocument.Word] {
        string.ranges(of: /\S+/).compactMap { range in
            boundingBox(for: range).map { box in RecognizedDocument.Word(text: String(string[range]), quad: RecognizedDocument.Quad(box, in: size)) }
        }
    }
}

extension VNRecognizedText {
    fileprivate func words(in size: CGSize) -> [RecognizedDocument.Word] {
        string.ranges(of: /\S+/).compactMap { range in
            (try? boundingBox(for: range)).map { box in
                RecognizedDocument.Word(text: String(string[range]), quad: RecognizedDocument.Quad(box, in: size))
            }
        }
    }
}

private func decodeOptions<Options: Decodable>(_ type: Options.Type, from data: Data) throws(DarwinExportsError) -> Options {
    do {
        return try JSONDecoder().decode(type, from: data)
    } catch {
        throw DarwinExportsError(subject: "recognition options", reason: .malformed(error as NSError))
    }
}

private func validateLanguages(_ identifiers: [String], against supported: [Locale.Language]) throws(DarwinExportsError) -> [Locale.Language] {
    let languages = matchRecognitionLanguages(identifiers.map(Locale.Language.init(identifier:)), against: supported)
    guard languages.unmatched.isEmpty else {
        let unmatched: [String] = languages.unmatched.map(\.minimalIdentifier)
        throw DarwinExportsError(subject: unmatched.formatted(.list(type: .and)), reason: .unsupported(supported: supported.map(\.minimalIdentifier)))
    }
    return languages.matched
}

private func performVision<Observation>(
    on image: CGImage,
    _ work: () async throws -> Observation,
) async throws(DarwinExportsError) -> Observation {
    do {
        return try await work()
    } catch {
        throw DarwinExportsError(subject: "\(image.width)x\(image.height) image", reason: .vision(error as NSError))
    }
}

private func encodeRecognition<Outcome: Encodable & Sendable>(_ outcome: Result<Outcome, DarwinExportsError>) -> UnsafeMutableRawPointer? {
    do {
        let json = String(decoding: try JSONEncoder().encode(FiniteFloatEncoder(EncodedResult(outcome))), as: UTF8.self)
        return unsafe Unmanaged.passRetained(json as CFString).toOpaque()
    } catch {
        return unsafe Unmanaged.passRetained(encodingFailureJSON as CFString).toOpaque()
    }
}

private func signalCondition(_ condition: NSCondition) {
    condition.withLock { condition.signal() }
}

private func captureOutcome<Value>(
    _ work: () async throws(DarwinExportsError) -> Value
) async -> Result<Value, DarwinExportsError> {
    do throws(DarwinExportsError) {
        return try .success(await work())
    } catch {
        return .failure(error)
    }
}

private func runAsyncRecognition<Outcome: Encodable & Sendable>(
    _ image: UnsafeRawPointer,
    _ options: UnsafePointer<CChar>,
    perform: @Sendable @escaping (CGImage, Data) async throws(DarwinExportsError) -> Outcome,
) -> UnsafeMutableRawPointer? {
    let picture: CGImage = unsafe Unmanaged<CGImage>.fromOpaque(image).takeUnretainedValue()
    let request = unsafe Data(String(cString: options).utf8)
    let answer = Mutex<Result<Outcome, DarwinExportsError>?>(nil)
    let condition = NSCondition()
    Thread.detachNewThread {
        Task.detached {
            let outcome = await captureOutcome { () async throws(DarwinExportsError) -> Outcome in
                try await perform(picture, request)
            }
            answer.withLock { held in held = outcome }
            signalCondition(condition)
        }
    }
    condition.withLock {
        while answer.withLock({ held in held == nil }) {
            condition.wait()
        }
    }
    let outcome = answer.withLock { held in held } ?? .failure(DarwinExportsError(subject: "DarwinExports", reason: .encoding))
    return unsafe encodeRecognition(outcome)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@c(rasm_recognize_document)
public func recognizeDocument(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    unsafe runAsyncRecognition(image, options) { picture, request throws(DarwinExportsError) in
        try await RecognizedDocument(recognizing: picture, options: request)
    }
}

@c(rasm_recognize_text)
public func recognizeText(_ image: UnsafeRawPointer, _ options: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    let picture: CGImage = unsafe Unmanaged<CGImage>.fromOpaque(image).takeUnretainedValue()
    let request = unsafe Data(String(cString: options).utf8)
    let outcome = Result { () throws(DarwinExportsError) -> [RecognizedTextLine] in
        try RecognizedTextLine.recognize(in: picture, options: request)
    }
    return unsafe encodeRecognition(outcome)
}
