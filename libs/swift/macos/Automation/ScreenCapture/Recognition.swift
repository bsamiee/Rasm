internal import Algorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Desktop
internal import Encoding
public import Foundation
internal import Imaging
internal import MemberwiseInit
public import Vision
internal import VisionRecognition

// --- [TYPES] ---------------------------------------------------------------------------

public struct Recognition: Sendable {
    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public static let standard = Self()

        public var enabledContrastRatio: Float = 0.625
        public var minimumEnabledContrast: Float = 0.08
        public var labelCandidateCount: Int = 10
        public var minimumTextHeightFraction: Float? = 0
        public var languages: [Locale.Language] = []
        public var customWords: [String] = []
        public var usesLanguageCorrection: Bool? = nil
        public var symbologies: [BarcodeSymbology]? = nil
    }

    enum Purpose: Sendable {
        case capture(delivered: CGSize)
        case labels(Set<String>)
    }

    public let text: [RecognizedText]
    public let barcodes: [RecognizedBarcode]
    public let tables: [RecognizedTable]
}

extension Recognition {
    static func recognize(in image: CGImage, frame: CGRect, language: Locale.Language, purpose: Purpose, policy: Policy = .standard) async throws(AutomationError) -> Self {
        var request = RecognizeDocumentsRequest()
        let (labels, delivered, capture): (Set<String>, CGSize, Bool) =
            switch purpose {
            case .capture(let size): ([], size, true)
            case .labels(let targets): (targets, CGSize(width: image.width, height: image.height), false)
            }
        let candidates = labels.isEmpty ? 1 : RecognizedTextObservation.candidateCount(policy.labelCandidateCount)
        request.textRecognitionOptions.maximumCandidateCount = candidates
        request.textRecognitionOptions.minimumTextHeightFraction = policy.minimumTextHeightFraction ?? request.textRecognitionOptions.minimumTextHeightFraction
        request.textRecognitionOptions.useLanguageCorrection = capture ? policy.usesLanguageCorrection ?? request.textRecognitionOptions.useLanguageCorrection : false
        request.customWords = policy.customWords
        request.barcodeDetectionOptions.enabled = capture
        request.barcodeDetectionOptions.symbologies = policy.symbologies ?? request.barcodeDetectionOptions.symbologies
        let unsupported = request.preferLanguages([language] + policy.languages)
        request.textRecognitionOptions.automaticallyDetectLanguage = !unsupported.isEmpty
        let documents: [DocumentObservation.Container]
        do throws(RecognitionError) { documents = try await request.observations(in: .image(image)).map(\.document) } catch .cancelled { throw .cancelled } catch .vision(let cause) {
            throw .foundation(cause)
        } catch { throw AutomationError(error) }
        let reach = labels.lazy.map { $0.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        let lines: [(text: String, box: NormalizedRect, trailing: Bool)] = documents.flatMap { document in
            let shortcuts = document.tables.lazy.flatMap { table in table.cellRows.joined().lazy.filter { $0.columnRange.lowerBound > 0 }.flatMap(\.content.text.lines) }
            let regions = capture ? [:] : Dictionary(grouping: shortcuts, by: \.transcript)
            return document.text.lines.flatMap { line in
                let trailing = regions[line.transcript]?.contains { $0.uuid == line.uuid || $0.boundingBox.cgRect.contains(line.boundingBox.cgRect) } == true
                let hits = matches(
                    (text: line.transcript, box: line.boundingBox), labels: labels, reach: reach, candidates: line.topCandidates(candidates), text: \.string,
                    boundingBox: { candidate, range in candidate.boundingBox(for: range)?.boundingBox })
                return hits.map { (text: $0.text, box: $0.box, trailing: trailing) }
            }
        }
        return try await place(lines, documents: capture ? documents : [], in: image, frame: frame, delivered: delivered, policy: policy)
    }

    static func matches<Candidate>(
        _ original: (text: String, box: NormalizedRect), labels: Set<String>, reach: Int, candidates: @autoclosure () -> [Candidate], text keyPath: KeyPath<Candidate, String>,
        boundingBox: (Candidate, Range<String.Index>) -> NormalizedRect?
    ) -> [(text: String, box: NormalizedRect)] {
        let isPlaced = !original.text.allSatisfy(\.isWhitespace) && original.box.cgRect.isFiniteNonEmpty
        let isWhole = reach == 0 || labels.contains(original.text)
        return !isPlaced
            ? []
            : isWhole
                ? [original]
                : candidates().firstNonNil { candidate -> [(text: String, box: NormalizedRect)]? in
                    let text = candidate[keyPath: keyPath]
                    let words = text.split(whereSeparator: \.isWhitespace)
                    let hits: [(range: Range<String.Index>, box: NormalizedRect)] = words.indices.compactMap { first in
                        words.indices[first...].prefix(reach).reversed().firstNonNil { last in
                            let span = words[first].startIndex..<words[last].endIndex
                            return labels.contains(String(text[span])) ? boundingBox(candidate, span).flatMap { $0.cgRect.isFiniteNonEmpty ? (range: span, box: $0) : nil } : nil
                        }
                    }
                    let ends = hits.lazy.reductions(text.startIndex) { end, hit in max(end, hit.range.upperBound) }
                    let outermost = zip(hits, ends).compactMap { hit, end in hit.range.upperBound > end ? (text: String(text[hit.range]), box: hit.box) : nil }
                    return outermost.nonEmpty
                } ?? [original]
    }

    static func place(
        _ lines: [(text: String, box: NormalizedRect, trailing: Bool)], documents: [DocumentObservation.Container], in image: CGImage, frame: CGRect, delivered: CGSize, policy: Policy,
        using context: CIContext = CapturePlan.imageContext
    ) async throws(AutomationError) -> Self {
        func finite(_ rect: CGRect) throws(AutomationError) -> CGRect {
            try AutomationError.require(rect.origin.isFinite && rect.size.isFinite, .refused)
            return rect
        }
        func placed(_ box: NormalizedRect) throws(AutomationError) -> CGRect { try finite(finite(box.toImageCoordinates(frame.size, origin: .upperLeft)).offsetBy(dx: frame.minX, dy: frame.minY)) }
        try AutomationError.checkCancellation()
        let pixels = CGSize(width: image.width, height: image.height)
        let regions = try lines.map { line throws(AutomationError) in try finite(line.box.toImageCoordinates(pixels)) }
        let contrasts = try await AutomationError.catching { try await image.contrasts(in: regions, using: context) }
        try AutomationError.checkCancellation()
        let threshold = max(policy.minimumEnabledContrast, (contrasts.max() ?? 0) * policy.enabledContrastRatio)
        return Self(
            text: try zip(lines, contrasts).map { line, contrast throws(AutomationError) in
                RecognizedText(
                    text: line.text, frame: try placed(line.box), imageFrame: try finite(line.box.toImageCoordinates(delivered, origin: .upperLeft)), enabled: contrast >= threshold,
                    trailing: line.trailing)
            },
            barcodes: try documents.flatMap(\.barcodes).map { code throws(AutomationError) in
                RecognizedBarcode(payload: code.payloadString, symbology: code.symbology, frame: try placed(code.boundingBox))
            },
            tables: try documents.flatMap(\.tables).map { table throws(AutomationError) in
                RecognizedTable(
                    rows: try table.cellRows.map { row throws(AutomationError) in
                        try row.map { cell throws(AutomationError) in
                            RecognizedTable.Cell(text: cell.content.text.transcript, frame: try placed(cell.content.boundingRegion.boundingBox), rowRange: cell.rowRange, columnRange: cell.columnRange)
                        }
                    }, frame: try placed(table.boundingRegion.boundingBox))
            })
    }
}

public struct RecognizedText: Encodable, Hashable, Sendable {
    private enum CodingKeys: CodingKey {
        case text
        case frame
        case imageFrame
        case enabled
    }

    public let text: String
    public let frame: CGRect
    public let imageFrame: CGRect
    public let enabled: Bool
    let trailing: Bool
}

public struct RecognizedBarcode: Encodable, Sendable {
    public let payload: String?
    public let symbology: BarcodeSymbology
    public let frame: CGRect
}

public struct RecognizedTable: Encodable, Sendable {
    public struct Cell: Encodable, Sendable {
        public let text: String
        public let frame: CGRect
        public let rowRange: ClosedRange<Int>
        public let columnRange: ClosedRange<Int>
    }

    public let rows: [[Cell]]
    public let frame: CGRect
}
