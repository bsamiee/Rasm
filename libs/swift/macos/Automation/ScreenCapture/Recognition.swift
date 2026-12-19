public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Rendering
internal import Vision
public import VisionRecognition

// --- [MODELS] --------------------------------------------------------------------------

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
    }

    public let rows: [[Cell]]
    public let frame: CGRect
}

public struct Recognition: Sendable {
    public struct Policy: Equatable, Sendable {
        public static let standard = Self()

        public var enabledContrastRatio: Float
        public var minimumEnabledContrast: Float
        public var labelCandidateCount: Int
        public var captureCandidateCount: Int
        public var minimumTextHeight: MinimumTextHeight

        public init(
            enabledContrastRatio: Float = 0.625, minimumEnabledContrast: Float = 0.08, labelCandidateCount: Int = DocumentRecognitionParameters.candidateCountRange.upperBound,
            captureCandidateCount: Int = DocumentRecognitionParameters.candidateCountRange.lowerBound, minimumTextHeight: MinimumTextHeight = .any
        ) {
            (self.enabledContrastRatio, self.minimumEnabledContrast, self.labelCandidateCount, self.captureCandidateCount, self.minimumTextHeight) = (
                enabledContrastRatio, minimumEnabledContrast, labelCandidateCount, captureCandidateCount, minimumTextHeight
            )
        }
    }

    enum Purpose: Sendable {
        case capture(delivered: CGSize)
        case labels(Set<String>)
    }

    public let text: [RecognizedText]
    public let barcodes: [RecognizedBarcode]
    public let tables: [RecognizedTable]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Recognition {
    static func recognize(in image: CGImage, frame: CGRect, language: Locale.Language, purpose: Purpose, policy: Policy = .standard) async throws(AutomationError) -> Self {
        let pixels = CGSize(width: image.width, height: image.height)
        let (labels, delivered, barcodes): (Set<String>, CGSize, Bool) =
            switch purpose {
            case .capture(let delivered): ([], delivered, true)
            case .labels(let labels): (labels, pixels, false)
            }
        let parameters = DocumentRecognitionParameters(
            minimumTextHeight: policy.minimumTextHeight, maximumCandidateCount: labels.isEmpty ? policy.captureCandidateCount : policy.labelCandidateCount, detectsBarcodes: barcodes)
        let result = try await AutomationError.catching(
            as: { (error: VisionRecognitionError) in
                switch error.reason {
                case .cancelled: .cancelled
                case .vision(let cause): .foundation(cause)
                case .unsupportedLanguages: .foundation(error as NSError)
                }
            },
            { () async throws(VisionRecognitionError) in
                try await VisionRecognizer.observeDocuments(in: image, options: RecognitionOptions(parameters: parameters, languages: [language], words: Array(labels)), allowingLanguageFallback: true)
            })
        let documents = result.documents.map(\.document)
        let placed = { (box: NormalizedRect) -> CGRect in box.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY) }
        let tables: [DocumentObservation.Container.Table] = documents.flatMap(\.tables)
        let trailing: Set<NormalizedRect> = Set(
            tables.flatMap(\.rows).flatMap { (row: [DocumentObservation.Container.Table.Cell]) -> [NormalizedRect] in
                row.map(\.content.text.lines).filter { lines in !lines.isEmpty }.dropFirst().joined().map(\.boundingBox)
            })
        let reach: Int = labels.map { label in label.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        let lines: [(text: String, box: NormalizedRect, trailing: Bool)] = documents.flatMap(\.text.lines).flatMap {
            (line: RecognizedTextObservation) -> [(text: String, box: NormalizedRect, trailing: Bool)] in
            let marked = trailing.contains(line.boundingBox)
            let matched: (candidate: Vision.RecognizedText, spans: [Range<String.Index>])? = line.topCandidates(result.request.textRecognitionOptions.maximumCandidateCount).lazy.map {
                (candidate: Vision.RecognizedText) -> (candidate: Vision.RecognizedText, spans: [Range<String.Index>]) in
                let words: [Substring] = candidate.string.split(whereSeparator: \.isWhitespace)
                let named: [Range<String.Index>] = words.indices.flatMap { first in words.indices[first...].prefix(reach).map { last in words[first].startIndex..<words[last].endIndex } }.filter {
                    span in labels.contains(String(candidate.string[span]))
                }
                return (candidate, named.filter { span in !named.contains { other in other != span && other.contains(span) } })
            }.first { match in !match.spans.isEmpty }
            return switch matched {
            case (let candidate, let found)?: found.map { span in (text: String(candidate.string[span]), box: candidate.boundingBox(for: span)?.boundingBox ?? line.boundingBox, trailing: marked) }
            case nil: [(text: line.transcript, box: line.boundingBox, trailing: marked)]
            }
        }
        let contrasts: [Float] = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(RenderingError) in
            try image.contrasts(in: lines.map { line in line.box.toImageCoordinates(pixels) }, using: CapturePlan.imageContext)
        }
        let threshold: Float = max(policy.minimumEnabledContrast, (contrasts.max() ?? 0) * policy.enabledContrastRatio)
        return Self(
            text: zip(lines, contrasts).map { line, contrast in
                RecognizedText(
                    text: line.text, frame: placed(line.box), imageFrame: line.box.toImageCoordinates(delivered, origin: .upperLeft), enabled: contrast >= threshold, trailing: line.trailing)
            }, barcodes: documents.flatMap(\.barcodes).map { code in RecognizedBarcode(payload: code.payloadString, symbology: String(describing: code.symbology), frame: placed(code.boundingBox)) },
            tables: tables.map { table in
                RecognizedTable(
                    rows: table.rows.map { row in row.map { cell in RecognizedTable.Cell(text: cell.content.text.transcript, frame: placed(cell.content.boundingRegion.boundingBox)) } },
                    frame: placed(table.boundingRegion.boundingBox))
            })
    }
}
