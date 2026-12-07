import CoreGraphics
import Foundation
import Synchronization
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
    let text: [RecognizedText]
    let barcodes: [RecognizedBarcode]
    let tables: [RecognizedTable]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Recognition {
    private static let languageCache: Mutex<[Locale.Language: Locale.Language?]> = Mutex([:])
    private static let enabledContrastRatio: Float = 0.625
    private static let minimumEnabledContrast: Float = 0.08

    private static func recognitionLanguage(for language: Locale.Language, from request: RecognizeDocumentsRequest) -> Locale.Language? {
        languageCache.withLock { cache in
            if let matched = cache[language] { return matched }
            let languages: [Locale.Language] = request.supportedRecognitionLanguages
            let supported: [String] = languages.map(\.minimalIdentifier)
            let listed: [String: Locale.Language] = Dictionary(zip(supported, languages)) { first, _ in first }
            let matched: Locale.Language? = Bundle.preferredLocalizations(from: supported, forPreferences: [language.minimalIdentifier]).first
                .flatMap { identifier in listed[identifier] }
                .flatMap { match in match.languageCode == language.languageCode ? match : nil }
            cache[language] = matched
            return matched
        }
    }

    static func recognize(
        in image: CGImage,
        delivered: CGSize? = nil,
        frame: CGRect,
        language: Locale.Language,
        labels: Set<String> = [],
        includeBarcodes: Bool = true,
        markTrailing: Bool = false,
    ) async throws(ApplicationFailure) -> Self {
        var request = RecognizeDocumentsRequest()
        if let matched = recognitionLanguage(for: language, from: request) {
            request.textRecognitionOptions.recognitionLanguages = [matched]
        } else {
            request.textRecognitionOptions.automaticallyDetectLanguage = true
        }
        request.textRecognitionOptions.minimumTextHeightFraction = 0
        request.textRecognitionOptions.maximumCandidateCount = labels.isEmpty ? 1 : 10
        if !labels.isEmpty { request.textRecognitionOptions.customWords = Array(labels) }
        request.barcodeDetectionOptions.enabled = includeBarcodes
        let subject = "ocr \(SIMD2<Double>(frame.minX, frame.minY).coordinates)"
        let documents: [DocumentObservation.Container]
        do { documents = try await request.perform(on: image).map(\.document) } catch VisionError.requestCancelled, is CancellationError {
            throw ApplicationFailure(subject: subject, reason: .cancelled)
        } catch {
            throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
        }
        let trailing: Set<NormalizedRect> =
            if markTrailing {
                Set(
                    documents.flatMap(\.tables).flatMap(\.rows).flatMap { (cells: [DocumentObservation.Container.Table.Cell]) -> [NormalizedRect] in
                        let filled: [[RecognizedTextObservation]] = cells.map(\.content.text.lines).filter { lines in !lines.isEmpty }
                        return filled.dropFirst().joined().map(\.boundingBox)
                    }
                )
            } else {
                []
            }
        let rows: [(text: String, box: NormalizedRect, trailing: Bool)] = extractLines(
            from: documents,
            labels: labels,
            trailing: trailing,
            maxCandidates: request.textRecognitionOptions.maximumCandidateCount,
        )
        let pixels = CGSize(width: image.width, height: image.height)
        let contrasts: [Float] = try image.contrasts(in: rows.map { row in row.box.toImageCoordinates(pixels) })
        let peakContrast: Float = contrasts.max() ?? 0
        let threshold: Float = max(Self.minimumEnabledContrast, peakContrast * Self.enabledContrastRatio)
        let recognizedText: [RecognizedText] = zip(rows, contrasts).map { row, contrast in
            RecognizedText(
                text: row.text,
                frame: row.box.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY),
                imageFrame: row.box.toImageCoordinates(delivered ?? pixels, origin: .upperLeft),
                enabled: contrast >= threshold,
                trailing: row.trailing,
            )
        }
        let barcodes: [RecognizedBarcode] =
            if includeBarcodes {
                documents.flatMap(\.barcodes).map { code in
                    RecognizedBarcode(
                        payload: code.payloadString,
                        symbology: code.symbology,
                        frame: code.boundingBox.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY),
                    )
                }
            } else {
                []
            }
        let tables: [RecognizedTable] = includeBarcodes ? extractTables(from: documents, frame: frame) : []
        return Self(text: recognizedText, barcodes: barcodes, tables: tables)
    }

    private static func extractTables(from documents: [DocumentObservation.Container], frame: CGRect) -> [RecognizedTable] {
        var result: [RecognizedTable] = []
        for document in documents {
            for table in document.tables {
                var tableRows: [[RecognizedTable.Cell]] = []
                tableRows.reserveCapacity(table.rows.count)
                for row in table.rows {
                    let cells: [RecognizedTable.Cell] = row.map { cell in
                        let rect: CGRect = cell.content.boundingRegion.boundingBox.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY)
                        return RecognizedTable.Cell(text: cell.content.text.transcript, frame: rect)
                    }
                    tableRows.append(cells)
                }
                let tableRect: CGRect = table.boundingRegion.boundingBox.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY)
                result.append(RecognizedTable(rows: tableRows, frame: tableRect))
            }
        }
        return result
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
