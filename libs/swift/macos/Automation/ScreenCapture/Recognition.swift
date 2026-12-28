internal import Algorithms
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Imaging
internal import MemberwiseInit
internal import Rendering
public import Vision
internal import VisionRecognition

// --- [TYPES] ---------------------------------------------------------------------------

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

public struct Recognition: Sendable {
    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public static let standard = Self()

        public var enabledContrastRatio: Float = 0.625
        public var minimumEnabledContrast: Float = 0.08
        public var labelCandidateCount: Int = 10
        public var minimumTextHeightFraction: Float? = 0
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
        let pixels = CGSize(width: image.width, height: image.height)
        let (labels, delivered, capture): (Set<String>, CGSize, Bool) =
            switch purpose {
            case .capture(let delivered): ([], delivered, true)
            case .labels(let labels): (labels, pixels, false)
            }
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.customWords = labels.sorted()
        let candidates = labels.isEmpty ? 1 : RecognizedTextObservation.candidateCount(policy.labelCandidateCount)
        request.textRecognitionOptions.maximumCandidateCount = candidates
        request.textRecognitionOptions.minimumTextHeightFraction = policy.minimumTextHeightFraction ?? request.textRecognitionOptions.minimumTextHeightFraction
        request.barcodeDetectionOptions.enabled = capture
        let unsupported = request.preferLanguages([language])
        request.textRecognitionOptions.automaticallyDetectLanguage = !unsupported.isEmpty
        let observations = try await Result { () async throws(RecognitionError) in try await request.observations(in: .image(image)) }.mapError { error -> AutomationError in
            switch error {
            case .cancelled: .cancelled
            case .vision(let cause): .foundation(cause)
            }
        }.get()
        let documents = observations.map(\.document)
        func placed(_ box: NormalizedRect) -> CGRect { box.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY) }
        let reach = labels.lazy.map { $0.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        let lines: [(text: String, box: NormalizedRect, trailing: Bool)] = documents.flatMap { document in
            let shortcuts: [RecognizedTextObservation] =
                capture ? [] : document.tables.flatMap { table in table.cellRows.joined().filter { $0.columnRange.lowerBound > 0 }.flatMap(\.content.text.lines) }
            let regions = Dictionary(grouping: shortcuts, by: \.transcript)
            return document.text.lines.flatMap { line in
                let trailing = regions[line.transcript]?.contains { $0.uuid == line.uuid || $0.boundingBox.cgRect.contains(line.boundingBox.cgRect) } == true
                return line.matches(labels, reach: reach, candidates: candidates).map { (text: $0.text, box: $0.box, trailing: trailing) }
            }
        }
        try AutomationError.checkCancellation()
        let contrasts = try await AutomationError.catching { try await image.contrasts(in: lines.map { $0.box.toImageCoordinates(pixels) }, using: CapturePlan.imageContext) }
        let threshold = max(policy.minimumEnabledContrast, (contrasts.max() ?? 0) * policy.enabledContrastRatio)
        return Self(
            text: zip(lines, contrasts).map { line, contrast in
                RecognizedText(
                    text: line.text, frame: placed(line.box), imageFrame: line.box.toImageCoordinates(delivered, origin: .upperLeft), enabled: contrast >= threshold, trailing: line.trailing)
            }, barcodes: capture ? documents.flatMap(\.barcodes).map { code in RecognizedBarcode(payload: code.payloadString, symbology: code.symbology, frame: placed(code.boundingBox)) } : [],
            tables: capture
                ? documents.flatMap(\.tables).map { table in
                    RecognizedTable(
                        rows: table.cellRows.map { row in
                            row.map { cell in
                                RecognizedTable.Cell(text: cell.content.text.transcript, frame: placed(cell.content.boundingRegion.boundingBox), rowRange: cell.rowRange, columnRange: cell.columnRange)
                            }
                        }, frame: placed(table.boundingRegion.boundingBox))
                } : [])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizedTextObservation {
    fileprivate func matches(_ labels: Set<String>, reach: Int, candidates: Int) -> [(text: String, box: NormalizedRect)] {
        let original = (text: transcript, box: boundingBox)
        switch original.text {
        case let text where text.allSatisfy(\.isWhitespace) || original.box.cgRect.isEmpty: return []
        case let text where reach == 0 || labels.contains(text): return [original]
        default:
            return topCandidates(candidates).firstNonNil { candidate -> [(text: String, box: NormalizedRect)]? in
                let text = candidate.string
                let words = text.split(whereSeparator: \.isWhitespace)
                let named = words.indices.flatMap { first in words.indices[first...].prefix(reach).map { last in words[first].startIndex..<words[last].endIndex } }.filter { span in
                    labels.contains(String(text[span]))
                }
                return named.isEmpty
                    ? nil
                    : named.filter { span in !named.contains { $0 != span && $0.contains(span) } }.compactMap { span in
                        candidate.boundingBox(for: span).flatMap { $0.boundingBox.cgRect.isEmpty ? nil : (text: String(text[span]), box: $0.boundingBox) }
                    }
            } ?? [original]
        }
    }
}
