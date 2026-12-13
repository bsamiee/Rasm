import CasePaths
import Concurrency
public import CoreFoundation
public import CoreGraphics
public import DarwinExportsABI
import Dispatch
import Encoding
package import Foundation
import ImageIO
import NaturalLanguage
import OrderedCollections
import Synchronization
package import Vision
import notify

// --- [TYPES] ---------------------------------------------------------------------------

package enum MinimumTextHeight {
    case visionDefault
    case fraction(Float)

    package static var any: Self { .fraction(0) }

    fileprivate var fraction: Float? {
        switch self {
        case .visionDefault: nil
        case .fraction(let value): value
        }
    }
}

private protocol RecognitionRequest: ImageProcessingRequest {
    associatedtype Parameters: Decodable
    associatedtype Outcome: Encodable, Sendable

    var supportedRecognitionLanguages: [Locale.Language] { get }

    init(_ parameters: Parameters, words: [String], correction: Bool?)
    mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?)

    func outcome(of observations: Result, geometry: RecognitionGeometry) -> Outcome
}

// --- [MODELS] --------------------------------------------------------------------------

private struct RecognitionOptions<Parameters: Decodable>: Decodable {
    private enum CodingKeys: CodingKey { case languages, words, automaticallyDetectsLanguage, usesLanguageCorrection, regionOfInterest, orientation }

    struct Region: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    let languages: [Locale.Language]
    let words: [String]
    let automaticallyDetectsLanguage: Bool?
    let usesLanguageCorrection: Bool?
    let regionOfInterest: NormalizedRect?
    let orientation: CGImagePropertyOrientation?
    let parameters: Parameters

    init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        languages = try fields.decodeField(forKey: .languages, as: [String].self).map(Locale.Language.init(identifier:))
        words = try fields.decodeField(forKey: .words)
        automaticallyDetectsLanguage = try fields.decodeField(forKey: .automaticallyDetectsLanguage)
        usesLanguageCorrection = try fields.decodeField(forKey: .usesLanguageCorrection)
        regionOfInterest =
            switch try fields.decodeField(forKey: .regionOfInterest, as: Region?.self) {
            case nil: nil
            case let region? where region.x >= 0 && region.y >= 0 && region.width > 0 && region.height > 0 && region.x + region.width <= 1 && region.y + region.height <= 1:
                NormalizedRect(x: region.x, y: 1 - region.y - region.height, width: region.width, height: region.height)
            case _?: throw .dataCorruptedError(forKey: .regionOfInterest, in: fields, debugDescription: "Region lies outside the unit square")
            }
        orientation =
            switch try fields.decodeField(forKey: .orientation, as: UInt32?.self).map(CGImagePropertyOrientation.init(rawValue:)) {
            case nil: nil
            case let orientation??: orientation
            case .some(nil): throw .dataCorruptedError(forKey: .orientation, in: fields, debugDescription: "Unsupported EXIF orientation")
            }
        parameters = try DecodingError.converting(at: decoder.codingPath) { try Parameters(from: decoder) }
    }
}

private struct RecognitionGeometry: Sendable {
    struct Quad: Encodable, Sendable {
        let upperLeft: CGPoint
        let upperRight: CGPoint
        let lowerLeft: CGPoint
        let lowerRight: CGPoint
    }

    let size: CGSize
    let region: NormalizedRect

    func quad(_ box: some QuadrilateralProviding) -> Quad? {
        let points = [box.topLeft, box.topRight, box.bottomLeft, box.bottomRight].map { $0.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft) }
        return points.allSatisfy { $0.x.isFinite && $0.y.isFinite } ? Quad(upperLeft: points[0], upperRight: points[1], lowerLeft: points[2], lowerRight: points[3]) : nil
    }

    func bounds(_ region: NormalizedRegion) -> CGRect? {
        let rect = region.boundingBox.toImageCoordinates(from: self.region, imageSize: size, origin: .upperLeft)
        return [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite) ? rect : nil
    }
}

private struct RecognizedLine: Encodable, Sendable {
    struct Word: Encodable, Sendable {
        let text: String
        let quad: RecognitionGeometry.Quad?
        let confidence: Float?

        init(_ observation: RecognizedTextObservation, geometry: RecognitionGeometry) { self.init(text: observation.transcript, quad: geometry.quad(observation), confidence: observation.confidence) }

        init(text: String, quad: RecognitionGeometry.Quad?, confidence: Float) {
            self.text = text
            self.quad = quad
            self.confidence = confidence.isFinite ? confidence : nil
        }
    }

    struct Candidate: Encodable, Sendable {
        let text: String
        let confidence: Float?

        init(_ candidate: Vision.RecognizedText) {
            text = candidate.string
            confidence = candidate.confidence.isFinite ? candidate.confidence : nil
        }
    }

    let text: String
    let confidence: Float?
    let quad: RecognitionGeometry.Quad?
    let words: [Word]
    let alternatives: [Candidate]?
    let languages: [String]
    let direction: String?
    let shouldWrapToNextLine: Bool?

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

private struct RecognizedDocument: Encodable, Sendable {
    struct Text: Encodable, Sendable {
        let transcript: String
        let bounds: CGRect?
        let alignment: String?
        let lines: [RecognizedLine]
        let words: [RecognizedLine.Word]?

        init(_ text: DocumentObservation.Container.Text, candidates: Int, geometry: RecognitionGeometry) {
            transcript = text.transcript
            bounds = geometry.bounds(text.boundingRegion)
            alignment = text.textAlignment.map { String(describing: $0) }
            let native = text.words
            lines = text.lines.map { RecognizedLine($0, candidates: candidates, geometry: geometry, words: native ?? []) }
            words = native.map { $0.map { RecognizedLine.Word($0, geometry: geometry) } }
        }
    }

    struct Barcode: Encodable, Sendable {
        let symbology: String
        let payloadText: String?
        let payloadData: Data?
        let quad: RecognitionGeometry.Quad?

        init(_ code: BarcodeObservation, geometry: RecognitionGeometry) {
            symbology = String(describing: code.symbology)
            payloadText = code.payloadString
            payloadData = code.payloadData
            quad = geometry.quad(code)
        }
    }

    struct Container: Encodable, Sendable {
        struct List: Encodable, Sendable {
            struct Item: Encodable, Sendable {
                let marker: String
                let markerType: String?
                let transcript: String
                let content: Container
            }

            let bounds: CGRect?
            let items: [Item]
        }

        struct Table: Encodable, Sendable {
            struct Cell: Encodable, Sendable {
                let rows: ClosedRange<Int>
                let columns: ClosedRange<Int>
                let content: Container
            }

            let bounds: CGRect?
            let cells: [Cell]
        }

        let bounds: CGRect?
        let text: Text
        let title: Text?
        let paragraphs: [Text]
        let barcodes: [Barcode]
        let lists: [List]
        let tables: [Table]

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
                let cells = OrderedSet(table.rows.joined())
                return Table(
                    bounds: geometry.bounds(table.boundingRegion),
                    cells: cells.map { Table.Cell(rows: $0.rowRange, columns: $0.columnRange, content: Self($0.content, geometry: geometry, read: read)) })
            }
        }
    }

    let documents: [Container]
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class RecognitionJob: Sendable {
    enum State: Sendable {
        case pending
        case ready(String)
        case failed

        func copy(to result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
            let (status, value): (RecognitionStatus, CFString?) =
                switch self {
                case .pending: (.pending, nil)
                case .failed: (.failed, nil)
                case .ready(let response): (.ready, response as CFString)
                }
            unsafe result.pointee = value
            return status
        }
    }

    private final class Completion: Sendable {
        let state = Mutex<State>(.pending)
        let notification: String

        init(notification: String) { self.notification = notification }

        func publish(_ response: String?) {
            state.withLock { $0 = response.map(State.ready) ?? .failed }
            _ = unsafe notify_post(notification)
        }
    }

    private let completion: Completion
    private let task: Task<Void, Never>
    var outcome: State { completion.state.withLock { $0 } }

    init(notification: String, work: @escaping @Sendable () async -> String?) {
        let completion = Completion(notification: notification)
        self.completion = completion
        task = Task.detached(executorPreference: recognitionQueue) { completion.publish(await work()) }
    }

    deinit { task.cancel() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognitionRequest {
    private static func recognize(_ image: CGImage, options: RecognitionOptions<Parameters>) async throws(DarwinExportsError) -> Outcome {
        var request = Self(options.parameters, words: options.words, correction: options.usesLanguageCorrection)
        let supported = request.supportedRecognitionLanguages
        let languages: [Locale.Language] =
            switch matchRecognitionLanguages(options.languages, against: supported) {
            case (let matched, []): matched
            case (_, let unmatched): throw .init(.unsupported(requested: unmatched, supported: supported))
            }
        request.selectLanguages(languages, detectsLanguage: options.automaticallyDetectsLanguage)
        request.regionOfInterest = options.regionOfInterest ?? request.regionOfInterest
        let classified = { (error: any Error) -> DarwinExportsError.Reason in
            switch error {
            case is CancellationError: .cancelled
            default: .vision(error as NSError)
            }
        }
        let observations: Self.Result = try await DarwinExportsError.catching(as: classified) { () async throws(any Error) in
            try Task.checkCancellation()
            return try await request.perform(on: image, orientation: options.orientation)
        }
        let size: CGSize =
            switch options.orientation {
            case .left, .leftMirrored, .right, .rightMirrored: CGSize(width: image.height, height: image.width)
            default: CGSize(width: image.width, height: image.height)
            }
        return request.outcome(of: observations, geometry: RecognitionGeometry(size: size, region: request.regionOfInterest))
    }

    private static func response(to json: Data, image: CGImage) async -> String? {
        let outcome = await Swift.Result { () async throws(DarwinExportsError) -> Outcome in
            let decoded: RecognitionOptions<Parameters> = try DarwinExportsError.catching(as: DarwinExportsError.Reason.malformed) { () throws(DecodingError) in
                switch String(data: json, encoding: .utf8) {
                case let text? where !text.utf8.contains(0):
                    try DecodingError.converting(at: []) { try JSONDecoder().decode(RecognitionOptions<Parameters>.self, from: json) }
                default: throw .dataCorrupted(.init(codingPath: [], debugDescription: "Options are not UTF-8 text without NUL bytes"))
                }
            }
            return try await recognize(image, options: decoded)
        }
        let encoder = JSONEncoder()
        let encode = { (outcome: Swift.Result<Outcome, DarwinExportsError>) -> Swift.Result<Data, DarwinExportsError> in
            Swift.Result { () throws(DarwinExportsError) -> Data in
                try DarwinExportsError.catching(as: DarwinExportsError.Reason.encoding) { () throws(EncodingError) in try EncodingError.converting(outcome, at: []) { try encoder.encode(EncodedResult(outcome)) } }
            }
        }
        return encode(outcome).flatMapError { error in encode(.failure(error)) }[case: \.success].map { String(decoding: $0, as: UTF8.self) }
    }

    fileprivate static func export(_ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
        let json = unsafe Data(bytes: options, count: max(0, optionsCount))
        let response = BlockingSlot<String?>.wait { deliver in Task.detached(executorPreference: recognitionQueue) { deliver(await Self.response(to: json, image: image)) } }
        return unsafe (response.map(RecognitionJob.State.ready) ?? .failed).copy(to: result)
    }

    fileprivate static func start(_ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, notification: UnsafePointer<CChar>) -> OpaquePointer? {
        switch unsafe String(validatingCString: notification) {
        case let name? where !name.isEmpty:
            let json = unsafe Data(bytes: options, count: max(0, optionsCount))
            let job = RecognitionJob(notification: name) { await Self.response(to: json, image: image) }
            return unsafe OpaquePointer(Unmanaged.passRetained(job).toOpaque())
        default: return nil
        }
    }
}

extension RecognizeDocumentsRequest: RecognitionRequest {
    // --- [PARAMETERS]

    fileprivate struct Parameters: Decodable {
        private enum CodingKeys: CodingKey { case minimumTextHeightFraction, maximumCandidateCount, detectsBarcodes }

        let minimumTextHeight: MinimumTextHeight
        let maximumCandidateCount: Int?
        let detectsBarcodes: Bool?

        init(from decoder: any Decoder) throws(DecodingError) {
            let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
            minimumTextHeight =
                switch (fields.contains(.minimumTextHeightFraction), try fields.decodeField(forKey: .minimumTextHeightFraction, as: Float?.self)) {
                case (false, _): .any
                case (true, nil): .visionDefault
                case (true, let value?) where (0...1).contains(value): .fraction(value)
                case (true, _?): throw .dataCorruptedError(forKey: .minimumTextHeightFraction, in: fields, debugDescription: "Fraction lies outside 0...1")
                }
            maximumCandidateCount =
                switch try fields.decodeField(forKey: .maximumCandidateCount, as: Int?.self) {
                case nil: nil
                case let count? where (1...10).contains(count): count
                case _?: throw .dataCorruptedError(forKey: .maximumCandidateCount, in: fields, debugDescription: "Count lies outside 1...10")
                }
            detectsBarcodes = try fields.decodeField(forKey: .detectsBarcodes)
        }
    }

    // --- [LANGUAGES]

    package static func recognitionLanguages(for requested: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
        matchRecognitionLanguages(requested, against: Self().supportedRecognitionLanguages)
    }

    fileprivate mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?) {
        textRecognitionOptions.recognitionLanguages = languages.isEmpty ? textRecognitionOptions.recognitionLanguages : languages
        textRecognitionOptions.automaticallyDetectLanguage = detectsLanguage ?? languages.isEmpty
    }

    // --- [REQUEST]

    package init(languages: [Locale.Language], words: [String], candidates: Int, barcodes: Bool, minimumTextHeight: MinimumTextHeight) {
        self.init()
        selectLanguages(languages, detectsLanguage: nil)
        textRecognitionOptions.customWords = words
        textRecognitionOptions.maximumCandidateCount = candidates
        barcodeDetectionOptions.enabled = barcodes
        textRecognitionOptions.minimumTextHeightFraction = minimumTextHeight.fraction ?? textRecognitionOptions.minimumTextHeightFraction
    }

    fileprivate init(_ parameters: Parameters, words: [String], correction: Bool?) {
        self.init()
        textRecognitionOptions.customWords = words
        textRecognitionOptions.useLanguageCorrection = correction ?? textRecognitionOptions.useLanguageCorrection
        barcodeDetectionOptions.enabled = parameters.detectsBarcodes ?? barcodeDetectionOptions.enabled
        textRecognitionOptions.maximumCandidateCount = parameters.maximumCandidateCount ?? textRecognitionOptions.maximumCandidateCount
        textRecognitionOptions.minimumTextHeightFraction = parameters.minimumTextHeight.fraction ?? textRecognitionOptions.minimumTextHeightFraction
    }

    // --- [OUTCOME]

    fileprivate func outcome(of observations: [DocumentObservation], geometry: RecognitionGeometry) -> RecognizedDocument {
        RecognizedDocument(
            documents: observations.map { observation in
                RecognizedDocument.Container(observation.document, geometry: geometry) { RecognizedDocument.Text($0, candidates: textRecognitionOptions.maximumCandidateCount, geometry: geometry) }
            })
    }
}

extension RecognizeTextRequest: RecognitionRequest {
    // --- [PARAMETERS]

    fileprivate struct Parameters: Decodable {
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

        private enum CodingKeys: CodingKey { case level, minimumTextHeightFraction }

        let level: Level
        let minimumTextHeightFraction: Float?

        init(from decoder: any Decoder) throws(DecodingError) {
            let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
            level = try fields.decodeField(forKey: .level)
            minimumTextHeightFraction =
                switch try fields.decodeField(forKey: .minimumTextHeightFraction, as: Float?.self) {
                case nil: nil
                case let value? where (0...1).contains(value): value
                case _?: throw .dataCorruptedError(forKey: .minimumTextHeightFraction, in: fields, debugDescription: "Fraction lies outside 0...1")
                }
        }
    }

    // --- [LANGUAGES]

    fileprivate mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?) {
        automaticallyDetectsLanguage = detectsLanguage ?? languages.isEmpty
        recognitionLanguages = languages.isEmpty ? recognitionLanguages : languages
    }

    // --- [REQUEST]

    fileprivate init(_ parameters: Parameters, words: [String], correction: Bool?) {
        self.init()
        recognitionLevel = parameters.level.recognitionLevel
        customWords = words
        usesLanguageCorrection = correction ?? usesLanguageCorrection
        minimumTextHeightFraction = parameters.minimumTextHeightFraction ?? minimumTextHeightFraction
    }

    // --- [OUTCOME]

    fileprivate func outcome(of observations: [RecognizedTextObservation], geometry: RecognitionGeometry) -> [RecognizedLine] {
        observations.map { RecognizedLine($0, candidates: 1, geometry: geometry) }
    }
}

private func matchRecognitionLanguages(_ requested: [Locale.Language], against supported: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
    let resolved = requested.map { language in
        let languageScript = language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
        let equivalent = supported.filter { candidate in
            let script = candidate.script ?? Locale.Language(identifier: candidate.maximalIdentifier).script
            return candidate.languageCode == language.languageCode && script == languageScript
        }
        let identifiers = equivalent.map(\.minimalIdentifier)
        let preferred = Bundle.preferredLocalizations(from: identifiers, forPreferences: [language.minimalIdentifier]).first.flatMap(identifiers.firstIndex(of:)).map { equivalent[$0] }
        return (requested: language, matched: preferred)
    }
    return (resolved.compactMap(\.matched), resolved.compactMap { $0.matched == nil ? $0.requested : nil })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private let recognitionQueue = DispatchSerialQueue(label: "DarwinExports.recognition")

@_cdecl("darwin_vision_document_recognize") @implementation public func recognizeDocument(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe RecognizeDocumentsRequest.export(image, options, optionsCount, result: result) }

@_cdecl("darwin_vision_text_recognize") @implementation public func recognizeText(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe RecognizeTextRequest.export(image, options, optionsCount, result: result) }

@_cdecl("darwin_vision_document_start") @implementation public func startDocumentRecognition(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ notification: UnsafePointer<CChar>
) -> OpaquePointer? { unsafe RecognizeDocumentsRequest.start(image, options, optionsCount, notification: notification) }

@_cdecl("darwin_vision_text_start") @implementation public func startTextRecognition(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ notification: UnsafePointer<CChar>
) -> OpaquePointer? { unsafe RecognizeTextRequest.start(image, options, optionsCount, notification: notification) }

@_cdecl("darwin_vision_request_copy_result") @implementation public func copyRecognitionResult(_ job: OpaquePointer, _ result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
    let held = unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(job)).takeUnretainedValue()
    return unsafe held.outcome.copy(to: result)
}

@c(darwin_vision_request_close) @implementation public func closeRecognition(_ job: OpaquePointer) { unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(job)).release() }
