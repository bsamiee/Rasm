internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Imaging
internal import MemberwiseInit
internal import Rendering
internal import Vision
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
    public let symbology: String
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
        public var captureCandidateCount: Int = 1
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
        let (labels, delivered, barcodes): (Set<String>, CGSize, Bool) =
            switch purpose {
            case .capture(let delivered): ([], delivered, true)
            case .labels(let labels): (labels, pixels, false)
            }
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.customWords = labels.sorted()
        let candidates = switch labels.isEmpty {
        case true: policy.captureCandidateCount
        case false: policy.labelCandidateCount
        }
        request.textRecognitionOptions.maximumCandidateCount = min(10, max(1, candidates))
        request.textRecognitionOptions.minimumTextHeightFraction = policy.minimumTextHeightFraction ?? request.textRecognitionOptions.minimumTextHeightFraction
        request.barcodeDetectionOptions.enabled = barcodes
        request.preferLanguages([language], detectingLanguage: language.bestMatch(among: request.supportedRecognitionLanguages) == nil)
        let observations = try await Result { () async throws(RecognitionError) in try await request.observations(in: .image(image)) }.mapError { error -> AutomationError in
            switch error {
            case .cancelled: .cancelled
            case .vision(let cause): .foundation(cause)
            }
        }.get()
        try AutomationError.checkCancellation()
        let documents = observations.map(\.document)
        let placed = { (box: NormalizedRect) -> CGRect in box.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY) }
        let tables: [DocumentObservation.Container.Table] = documents.flatMap(\.tables)
        let trailing = Set(tables.lazy.flatMap(\.rows).joined().filter { $0.columnRange.lowerBound > 0 }.flatMap(\.content.text.lines))
        let trailingByText = Dictionary(grouping: trailing, by: \.transcript).mapValues { $0.map { placed($0.boundingBox) } }
        let reach: Int = labels.map { label in label.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        let lines: [(text: String, box: NormalizedRect, trailing: Bool)] = documents.flatMap(\.text.lines).flatMap {
            (line: RecognizedTextObservation) -> [(text: String, box: NormalizedRect, trailing: Bool)] in
            let marked = trailing.contains(line) || trailingByText[line.transcript]?.contains { $0.contains(placed(line.boundingBox)) } == true
            let original = (text: line.transcript, box: line.boundingBox, trailing: marked)
            return switch labels.isEmpty {
            case true: [original]
            case false:
                line.topCandidates(request.textRecognitionOptions.maximumCandidateCount).lazy.map { candidate in
                    let words = candidate.string.split(whereSeparator: \.isWhitespace)
                    let named = words.indices.flatMap { first in
                        words.indices[first...].prefix(reach).map { last in words[first].startIndex..<words[last].endIndex }
                    }.filter { labels.contains(String(candidate.string[$0])) }
                    return named.filter { span in !named.contains { $0 != span && $0.contains(span) } }.compactMap { span in
                        candidate.boundingBox(for: span).map { (text: String(candidate.string[span]), box: $0.boundingBox, trailing: marked) }
                    }
                }.first { !$0.isEmpty } ?? [original]
            }
        }
        let contrasts: [Float] = try await AutomationError.catching { try await image.contrasts(in: lines.map { line in line.box.toImageCoordinates(pixels) }, using: CapturePlan.imageContext) }
        let threshold: Float = max(policy.minimumEnabledContrast, (contrasts.max() ?? 0) * policy.enabledContrastRatio)
        return Self(
            text: zip(lines, contrasts).map { line, contrast in
                RecognizedText(
                    text: line.text, frame: placed(line.box), imageFrame: line.box.toImageCoordinates(delivered, origin: .upperLeft), enabled: contrast >= threshold, trailing: line.trailing)
            }, barcodes: documents.flatMap(\.barcodes).map { code in RecognizedBarcode(payload: code.payloadString, symbology: String(describing: code.symbology), frame: placed(code.boundingBox)) },
            tables: tables.map { table in
                RecognizedTable(
                    rows: table.rows.enumerated().map { index, row in
                        row.filter { $0.rowRange.lowerBound == index }.uniqued(on: \.columnRange).map { cell in
                            RecognizedTable.Cell(
                                text: cell.content.text.transcript, frame: placed(cell.content.boundingRegion.boundingBox), rowRange: cell.rowRange, columnRange: cell.columnRange)
                        }
                    },
                    frame: placed(table.boundingRegion.boundingBox))
            })
    }
}
