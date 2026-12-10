import CoreGraphics
import DarwinExports
import Foundation
import Vision

// --- [MODELS] --------------------------------------------------------------------------

struct RecognizedText: Encodable, Hashable, Sendable {
    private enum CodingKeys: CodingKey {
        case text, frame, imageFrame, enabled
    }

    let text: String
    let frame: CGRect
    let imageFrame: CGRect
    let enabled: Bool
    let trailing: Bool
}

struct RecognizedBarcode: Encodable, Sendable {
    private enum CodingKeys: CodingKey {
        case payload, symbology, frame
    }

    let payload: String?
    let symbology: BarcodeSymbology
    let frame: CGRect

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(payload, forKey: .payload)
        try fields.encode(String(describing: symbology), forKey: .symbology)
        try fields.encode(frame, forKey: .frame)
    }
}

struct RecognizedTable: Encodable, Sendable {
    struct Cell: Encodable, Sendable {
        let text: String
        let frame: CGRect
    }

    let rows: [[Cell]]
    let frame: CGRect
}

struct Recognition: Sendable {
    enum Purpose: Sendable {
        case capture(delivered: CGSize)
        case labels(Set<String>)
    }

    let text: [RecognizedText]
    let barcodes: [RecognizedBarcode]
    let tables: [RecognizedTable]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Recognition {
    private static let enabledContrastRatio: Float = 0.625
    private static let minimumEnabledContrast: Float = 0.08

    static func recognize(in image: CGImage, frame: CGRect, language: Locale.Language, purpose: Purpose) async throws(AutomationError) -> Self {
        let pixels = CGSize(width: image.width, height: image.height)
        let (labels, delivered, barcodes): (Set<String>, CGSize, Bool) =
            switch purpose {
                case .capture(let delivered): ([], delivered, true)
                case .labels(let labels): (labels, pixels, false)
            }
        let request = RecognizeDocumentsRequest(
            languages: RecognizeDocumentsRequest.recognitionLanguages(for: [language]).matched,
            words: Array(labels),
            candidates: labels.isEmpty ? 1 : 10,
            barcodes: barcodes,
        )
        let subject = "ocr \(SIMD2<Double>(frame.minX, frame.minY).coordinates)"
        let documents: [DocumentObservation.Container] = try await Result { () async throws -> [DocumentObservation.Container] in
            try await request.perform(on: image).map(\.document)
        }
        .mapError { error throws(AutomationError) in
            if error is CancellationError || (error as? VisionError) == .requestCancelled {
                return AutomationError(subject: subject, reason: .cancelled)
            }
            return AutomationError(subject: subject, reason: .foundation(error as NSError))
        }
        .get()
        let placed = { (box: NormalizedRect) -> CGRect in box.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY) }
        let trailing: Set<NormalizedRect> = Set(
            documents.flatMap(\.tables).flatMap(\.rows).flatMap { (cells: [DocumentObservation.Container.Table.Cell]) -> [NormalizedRect] in
                let filled: [[RecognizedTextObservation]] = cells.map(\.content.text.lines).filter { lines in !lines.isEmpty }
                return filled.dropFirst().joined().map(\.boundingBox)
            }
        )
        let rows: [(text: String, box: NormalizedRect, trailing: Bool)] = extractLines(
            from: documents,
            labels: labels,
            trailing: trailing,
            maxCandidates: request.textRecognitionOptions.maximumCandidateCount,
        )
        let contrasts: [Float] = try image.regionContrasts(in: rows.map { row in row.box.toImageCoordinates(pixels) })
        let threshold: Float = max(Self.minimumEnabledContrast, (contrasts.max() ?? 0) * Self.enabledContrastRatio)
        return Self(
            text: zip(rows, contrasts).map { row, contrast in
                RecognizedText(text: row.text, frame: placed(row.box), imageFrame: row.box.toImageCoordinates(delivered, origin: .upperLeft), enabled: contrast >= threshold, trailing: row.trailing)
            },
            barcodes: documents.flatMap(\.barcodes).map { code in RecognizedBarcode(payload: code.payloadString, symbology: code.symbology, frame: placed(code.boundingBox)) },
            tables: documents.flatMap(\.tables).map { table in
                RecognizedTable(
                    rows: table.rows.map { row in row.map { cell in RecognizedTable.Cell(text: cell.content.text.transcript, frame: placed(cell.content.boundingRegion.boundingBox)) } },
                    frame: placed(table.boundingRegion.boundingBox),
                )
            },
        )
    }

    private static func extractLines(
        from documents: [DocumentObservation.Container],
        labels: Set<String>,
        trailing: Set<NormalizedRect>,
        maxCandidates: Int,
    ) -> [(text: String, box: NormalizedRect, trailing: Bool)] {
        guard !labels.isEmpty else {
            return documents.flatMap(\.text.lines).map { line in
                (text: line.transcript, box: line.boundingBox, trailing: trailing.contains(line.boundingBox))
            }
        }
        let reach: Int = labels.map { label in label.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        return documents.flatMap(\.text.lines).flatMap { line -> [(text: String, box: NormalizedRect, trailing: Bool)] in
            let marked: Bool = trailing.contains(line.boundingBox)
            let matched: (candidate: Vision.RecognizedText, text: String, spans: [Range<String.Index>])? = line.topCandidates(maxCandidates).lazy
                .map { candidate -> (candidate: Vision.RecognizedText, text: String, spans: [Range<String.Index>]) in
                    let text: String = candidate.string
                    let words: [Substring] = text.split(whereSeparator: \.isWhitespace)
                    let spans: [Range<String.Index>] = words.indices
                        .flatMap { first in zip(repeatElement(first, count: reach), words.indices[first...]) }
                        .map { first, last in words[first].startIndex..<words[last].endIndex }
                        .filter { span in labels.contains(String(text[span])) }
                    return (candidate: candidate, text: text, spans: spans)
                }
                .first { match in !match.spans.isEmpty }
            guard let matched else { return [(text: line.transcript, box: line.boundingBox, trailing: marked)] }
            let kept: [Range<String.Index>] = matched.spans.filter { span in
                !matched.spans.contains { other in other != span && other.lowerBound <= span.lowerBound && span.upperBound <= other.upperBound }
            }
            return kept.map { span in
                let box: NormalizedRect = matched.candidate.boundingBox(for: span)?.boundingBox ?? line.boundingBox
                return (text: String(matched.text[span]), box: box, trailing: marked)
            }
        }
    }
}
