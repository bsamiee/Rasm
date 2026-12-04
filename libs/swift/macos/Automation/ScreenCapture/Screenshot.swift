import Accelerate
import AppKit
import CasePathsCore
import Concurrency
package import CoreGraphics
import CoreImage.CIFilterBuiltins
import CoreText
import Encoding
package import Foundation
import ImageIO
import Privacy
import Processes
import SPI.SkyLight
@unsafe @preconcurrency import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers
import Vision

// --- [CONSTANTS] -----------------------------------------------------------------------

let rendering = CIContext(options: [.workingColorSpace: NSNull()])

// --- [MODELS] --------------------------------------------------------------------------

package enum CaptureSource: TaggedDecoding, Hashable, Sendable {
    case windows(numbers: [CGWindowID])
    case element(ref: Int)
    case region(frame: CGRect)

    package enum Tag: String {
        case windows, element, region
    }

    private enum Field: CodingKey {
        case numbers, ref, frame
    }

    var ref: Int? { if case .element(let ref) = self { ref } else { nil } }

    package init(tag: Tag, from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        self =
            switch tag {
                case .windows: .windows(numbers: try fields.decode([CGWindowID].self, forKey: .numbers))
                case .element: .element(ref: try fields.decode(Int.self, forKey: .ref))
                case .region: .region(frame: try fields.decode(CGRect.self, forKey: .frame))
            }
    }
}

package struct LongestSide: RawRepresentable, Decodable, Sendable {
    package let rawValue: Int

    package init?(rawValue: Int) {
        guard rawValue > 0 else { return nil }
        self.rawValue = rawValue
    }
}

package struct Annotation: Decodable, Sendable {
    let frame: CGRect
    let label: String
}

struct RecognizedText: Encodable, Hashable, Sendable {
    private enum CodingKeys: CodingKey {
        case text, frame, enabled
    }

    let text: String
    let frame: CGRect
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

struct Recognition: Sendable {
    let text: [RecognizedText]
    let barcodes: [RecognizedBarcode]
}

package struct RecordingOptions: Decodable, Sendable {
    let source: CaptureSource
    let longestSide: LongestSide?
    let keyFrameLimit: KeyFrameLimit
}

package enum CaptureMode: TaggedDecoding, Sendable {
    package enum Tag: String, Decodable, Sendable {
        case still, recording
    }

    private enum CodingKeys: CodingKey {
        case annotations, text, keyFrameLimit, duration, movie
    }

    case still(annotations: [Annotation], text: Bool)
    case recording(keyFrameLimit: KeyFrameLimit, duration: Duration, movie: URL?)

    package init(tag: Tag, from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self =
            switch tag {
                case .still:
                    try .still(
                        annotations: fields.decode([Annotation].self, forKey: .annotations),
                        text: fields.decodeIfPresent(Bool.self, forKey: .text) ?? false,
                    )
                case .recording:
                    try .recording(
                        keyFrameLimit: fields.decode(KeyFrameLimit.self, forKey: .keyFrameLimit),
                        duration: .milliseconds(fields.decode(Double.self, forKey: .duration)),
                        movie: fields.decodeIfPresent(URL.self, forKey: .movie),
                    )
            }
    }
}

package struct Screenshot: Encodable, Sendable {
    private enum CodingKeys: CodingKey {
        case png, width, height, frame, windows, backingStore, document, activation, text, barcodes
    }

    let image: CGImage
    let frame: CGRect
    let windows: [CGWindowID]
    let backingStore: Bool
    let document: URL?
    var activation: ApplicationSession.ActivationState?
    let recognized: Recognition?

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(image.png(), forKey: .png)
        try fields.encode(image.width, forKey: .width)
        try fields.encode(image.height, forKey: .height)
        try fields.encode(frame, forKey: .frame)
        try fields.encode(windows, forKey: .windows)
        try fields.encode(backingStore, forKey: .backingStore)
        try fields.encodeIfPresent(document, forKey: .document)
        try fields.encodeIfPresent(activation, forKey: .activation)
        if let lines = recognized?.text, !lines.isEmpty { try fields.encode(lines, forKey: .text) }
        if let codes = recognized?.barcodes, !codes.isEmpty { try fields.encode(codes, forKey: .barcodes) }
    }
}

struct CapturePlan {
    // --- [CONTENT]

    enum Content {
        case composite(SCContentFilter, windows: [SCWindow], displays: [SCDisplay])
        case displays([(filter: SCContentFilter, frame: CGRect)], windows: [SCWindow])
        case region(scale: Float)
        case backingStore(InstanceState.Window)
    }

    let content: Content
    let frame: CGRect
    let subject: String

    var windows: [CGWindowID] {
        switch content {
            case .composite(_, let windows, _), .displays(_, let windows): windows.map(\.windowID)
            case .region: []
            case .backingStore(let row): [row.number]
        }
    }

    var backingStore: Bool { if case .backingStore = content { true } else { false } }

    func fit(at scale: CGFloat, longestSide: LongestSide?) -> (width: Int, height: Int) {
        let factor: CGFloat = scale * min(1, longestSide.map { limit in CGFloat(limit.rawValue) / (max(frame.width, frame.height) * scale) } ?? 1)
        return (max(1, Int((frame.width * factor).rounded())), max(1, Int((frame.height * factor).rounded())))
    }

    // --- [CAPTURE]

    private static func take(subject: String, _ work: @escaping @Sendable () async throws -> SCScreenshotOutput) async throws(ApplicationFailure) -> CGImage {
        try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) { () async throws(ApplicationFailure) -> CGImage in
            let output: SCScreenshotOutput
            do { output = try await work() } catch is CancellationError {
                throw ApplicationFailure(subject: subject, reason: .cancelled)
            } catch {
                throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
            }
            guard let image = output.sdrImage else { throw ApplicationFailure(subject: subject, reason: .absent) }
            return image
        }
    }

    func capture(longestSide: LongestSide?) async throws(ApplicationFailure) -> CGImage {
        let subject = "capture \(self.subject)"
        let parts: [(filter: SCContentFilter, frame: CGRect)]
        switch content {
            case .region(let density):
                let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
                let configuration = SCScreenshotConfiguration()
                configuration.showsCursor = false
                configuration.width = size.width
                configuration.height = size.height
                return try await Self.take(subject: subject) { try await SCScreenshotManager.captureScreenshot(rect: frame, configuration: configuration) }
            case .composite(let filter, let windows, let displays) where filter.style == .window && !displays.isEmpty:
                let shown: [SCDisplay] = displays.filter { display in display.frame.intersects(frame) }
                let regions: [(filter: SCContentFilter, frame: CGRect)] = shown.map { display in
                    (SCContentFilter(display: display, including: windows), frame.intersection(display.frame))
                }
                do throws(ApplicationFailure) {
                    return try await Self(content: .composite(filter, windows: windows, displays: []), frame: frame, subject: self.subject).capture(longestSide: longestSide)
                } catch let refusal where refusal.reason.is(\.foundation) && !regions.isEmpty {
                    do throws(ApplicationFailure) {
                        return try await Self(content: .displays(regions, windows: windows), frame: frame, subject: self.subject).capture(longestSide: longestSide)
                    } catch let second where second.reason.is(\.foundation) {
                        throw ApplicationFailure(subject: subject, reason: .attempts([refusal, second]))
                    }
                }
            case .composite(let filter, _, _): parts = [(filter, frame)]
            case .displays(let held, _): parts = held
            case .backingStore(let row):
                let captured: AnyObject? = (unsafe SLSHWCaptureWindowList(SLSMainConnectionID(), [row.number], 1, [.ignoreGlobalClipShape, .bestResolution]) as? [AnyObject])?.first
                guard let stored = captured.flatMap({ image in unsafe CFGetTypeID(image) == CGImage.typeID ? unsafeDowncast(image, to: CGImage.self) : nil }) else {
                    throw ApplicationFailure(subject: "\(row)", reason: .noBackingStore)
                }
                let source = CIImage(cgImage: stored)
                let peak = CIFilter.areaMaximumAlpha()
                peak.inputImage = source
                peak.extent = source.extent
                guard let output = peak.outputImage else { throw ApplicationFailure(subject: "\(row)", reason: .refused) }
                var alpha: UInt8 = 0
                unsafe rendering.render(output, toBitmap: &alpha, rowBytes: MemoryLayout<UInt8>.size, bounds: output.extent, format: .A8, colorSpace: nil)
                guard alpha > 0 else { throw ApplicationFailure(subject: "\(row)", reason: .noBackingStore) }
                let scale: (x: CGFloat, y: CGFloat) = (source.extent.width / row.frame.width, source.extent.height / row.frame.height)
                let size: (width: Int, height: Int) = fit(at: scale.x, longestSide: longestSide)
                let area = CGRect(x: (frame.minX - row.frame.minX) * scale.x, y: (row.frame.maxY - frame.maxY) * scale.y, width: frame.width * scale.x, height: frame.height * scale.y)
                let placed: CIImage = source.transformed(
                    by: CGAffineTransform(scaleX: CGFloat(size.width) / area.width, y: CGFloat(size.height) / area.height).translatedBy(x: -area.minX, y: -area.minY),
                    highQualityDownsample: true,
                )
                guard let scaled = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: size.width, height: size.height), format: .RGBA8, colorSpace: stored.colorSpace) else {
                    throw ApplicationFailure(subject: subject, reason: .absent)
                }
                return scaled
        }
        let density: Float = parts.map(\.filter.pointPixelScale).max() ?? 1
        let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
        let across: CGFloat = CGFloat(size.width) / frame.width
        let down: CGFloat = CGFloat(size.height) / frame.height
        var shots: [(image: CGImage, frame: CGRect)] = []
        for (filter, part) in parts {
            let configuration = SCScreenshotConfiguration()
            configuration.showsCursor = false
            configuration.ignoreShadows = true
            configuration.width = max(1, Int((part.width * across).rounded()))
            configuration.height = max(1, Int((part.height * down).rounded()))
            configuration.sourceRect = part.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY)
            let image: CGImage = try await Self.take(subject: subject) { try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration) }
            shots.append((image, part))
        }
        if let only = shots.first, shots.count == 1, only.frame == frame { return only.image }
        let placed: CIImage = shots.reduce(CIImage.empty()) { joint, shot in
            let offset = CGAffineTransform(translationX: (shot.frame.minX - frame.minX) * across, y: (frame.maxY - shot.frame.maxY) * down)
            return CIImage(cgImage: shot.image).transformed(by: offset).composited(over: joint)
        }
        guard let joined = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: size.width, height: size.height), format: .RGBA8, colorSpace: shots.first?.image.colorSpace) else {
            throw ApplicationFailure(subject: subject, reason: .absent)
        }
        return joined
    }
}

extension InstanceState.Window: CustomStringConvertible {
    var description: String { title.map { title in "window \(AttributeValue.Scalar.text(title))" } ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    package func png() throws(ApplicationFailure) -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw ApplicationFailure(subject: UTType.png.identifier, reason: .noEncoder(extensions: []))
        }
        CGImageDestinationAddImage(destination, self, [kCGImageDestinationOptimizeColorForSharing: true] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ApplicationFailure(subject: "png \(width)x\(height)", reason: .absent) }
        return encoded as Data
    }

    func draw(_ annotations: [Annotation], in area: CGRect) throws(ApplicationFailure) -> CGImage {
        let meeting: [Annotation] = annotations.filter { annotation in annotation.frame.intersects(area) }
        guard !meeting.isEmpty else { return self }
        let subject = "annotations \(width)x\(height)"
        guard let space = colorSpace,
            let context = unsafe CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            )
        else {
            throw ApplicationFailure(subject: subject, reason: .absent)
        }
        let scale: (x: CGFloat, y: CGFloat) = (CGFloat(width) / area.width, CGFloat(height) / area.height)
        let pixel: CGFloat = min(scale.x, scale.y)
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize * max(1, pixel) / pixel, weight: .semibold)
        let frames: [CGRect] = meeting.map(\.frame)
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale.x, y: -scale.y)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setLineWidth(max(1, pixel) / pixel)
        context.setStrokeColor(NSColor.systemRed.cgColor)
        context.addRects(frames)
        context.strokePath()
        var placed: [CGRect] = []
        for annotation in meeting {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: annotation.label, attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true])
            )
            let bounds: CGRect = CTLineGetBoundsWithOptions(line, .excludeTypographicLeading)
            let size = CGSize(width: bounds.width + bounds.maxY / 2, height: bounds.height)
            let beside: [CGRect] = [
                CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.minY - size.height), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.maxY), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.maxX, y: annotation.frame.minY), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.minX - size.width, y: annotation.frame.minY), size: size),
            ]
            let corner = CGPoint(x: min(max(annotation.frame.minX, area.minX), area.maxX - size.width), y: min(max(annotation.frame.minY, area.minY), area.maxY - size.height))
            let label: CGRect =
                beside.first { spot in
                    area.contains(spot) && placed.allSatisfy { held in !spot.intersects(held) }
                        && frames.allSatisfy { other in other.contains(annotation.frame) || !spot.intersects(other) }
                } ?? CGRect(origin: corner, size: size)
            placed.append(label)
            context.setFillColor(NSColor.systemRed.cgColor)
            context.fill(label)
            context.setFillColor(NSColor.white.cgColor)
            context.textPosition = CGPoint(x: label.minX + bounds.maxY / 4, y: label.minY + bounds.maxY)
            CTLineDraw(line, context)
        }
        guard let marked = context.makeImage() else { throw ApplicationFailure(subject: subject, reason: .absent) }
        return marked
    }

    func drew(after first: CGImage, _ second: CGImage) throws(ApplicationFailure) -> Bool {
        guard [first, second].allSatisfy({ still in still.width == width && still.height == height }) else { return true }
        let refusal = ApplicationFailure(subject: "drawn \(width)x\(height)", reason: .refused)
        let after = CIImage(cgImage: self)
        let stills: [CIImage] = [CIImage(cgImage: first), CIImage(cgImage: second), after]
        let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)
        let code = CGFloat(UInt8.max)
        let lanes: [[CIImage]] = try [
            stills.map { still in still.settingAlphaOne(in: still.extent) },
            stills.map { still throws(ApplicationFailure) -> CIImage in
                let coverage = CIFilter.colorMatrix()
                coverage.inputImage = still
                coverage.rVector = alpha
                coverage.gVector = alpha
                coverage.bVector = alpha
                coverage.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                coverage.biasVector = alpha
                guard let lane = coverage.outputImage else { throw refusal }
                return lane
            },
        ]
        let drawn: [CIImage] = try lanes.map { lane throws(ApplicationFailure) -> CIImage in
            let changes: [CIImage] = try zip(lane, lane.dropFirst()).map { back, front throws(ApplicationFailure) -> CIImage in
                let difference = CIFilter.differenceBlendMode()
                difference.inputImage = front
                difference.backgroundImage = back
                let scaled = CIFilter.colorMatrix()
                scaled.inputImage = difference.outputImage
                scaled.rVector = CIVector(x: code, y: 0, z: 0, w: 0)
                scaled.gVector = CIVector(x: 0, y: code, z: 0, w: 0)
                scaled.bVector = CIVector(x: 0, y: 0, z: code, w: 0)
                let clamped = CIFilter.colorClamp()
                clamped.inputImage = scaled.outputImage
                guard let change = clamped.outputImage else { throw refusal }
                return change
            }
            let stable = CIFilter.colorInvert()
            stable.inputImage = changes.first
            let drawing = CIFilter.multiplyBlendMode()
            drawing.inputImage = changes.last
            drawing.backgroundImage = stable.outputImage
            guard let mask = drawing.outputImage else { throw refusal }
            return mask
        }
        let joined = CIFilter.maximumCompositing()
        joined.inputImage = drawn.last
        joined.backgroundImage = drawn.first
        let peak = CIFilter.areaMaximum()
        peak.inputImage = joined.outputImage
        peak.extent = after.extent
        guard let output = peak.outputImage else { throw refusal }
        var pixel: SIMD4<UInt8> = .zero
        unsafe rendering.render(output, toBitmap: &pixel, rowBytes: MemoryLayout<SIMD4<UInt8>>.size, bounds: output.extent, format: .RGBA8, colorSpace: nil)
        return SIMD3(pixel.x, pixel.y, pixel.z) != .zero
    }

    func contrasts(in regions: [CGRect]) throws(ApplicationFailure) -> [Float] {
        let refusal = ApplicationFailure(subject: "contrast \(width)x\(height)", reason: .refused)
        let matrix = vImage_ARGBToYpCbCrMatrix.itu_R_709_2
        let weights = CIVector(x: CGFloat(matrix.R_Yp), y: CGFloat(matrix.G_Yp), z: CGFloat(matrix.B_Yp), w: 0)
        let luma = CIFilter.colorMatrix()
        luma.inputImage = CIImage(cgImage: self)
        luma.rVector = weights
        luma.gVector = weights
        luma.bVector = weights
        let plane: CIImage? = luma.outputImage
        return try regions.map { (region: CGRect) throws(ApplicationFailure) -> Float in
            let range = CIFilter.areaMinMaxRed()
            range.inputImage = plane
            range.extent = region.integral
            guard let output = range.outputImage else { throw refusal }
            var pixel: SIMD4<Float> = .zero
            unsafe rendering.render(output, toBitmap: &pixel, rowBytes: MemoryLayout<SIMD4<Float>>.size, bounds: output.extent, format: .RGBAf, colorSpace: nil)
            return pixel.y - pixel.x
        }
    }
}

extension Data {
    package func scale(longestSide: LongestSide) throws(ApplicationFailure) -> CGImage {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: longestSide.rawValue] as CFDictionary
        guard let image = CGImageSourceCreateWithData(self as CFData, nil).flatMap({ source in CGImageSourceCreateThumbnailAtIndex(source, 0, options) }) else {
            throw ApplicationFailure(subject: "image", reason: .absent)
        }
        return image
    }
}

extension Screenshot {
    private static let languageCache: Mutex<[Locale.Language: Locale.Language?]> = Mutex([:])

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

    static func recognize(in image: CGImage, frame: CGRect, language: Locale.Language, labels: Set<String> = []) async throws(ApplicationFailure) -> Recognition {
        var request = RecognizeDocumentsRequest()
        if let matched = recognitionLanguage(for: language, from: request) {
            request.textRecognitionOptions.recognitionLanguages = [matched]
        } else {
            request.textRecognitionOptions.automaticallyDetectLanguage = true
        }
        request.textRecognitionOptions.minimumTextHeightFraction = 0
        request.textRecognitionOptions.maximumCandidateCount = 10
        request.barcodeDetectionOptions.enabled = true
        let subject = "ocr \(SIMD2<Double>(frame.minX, frame.minY).coordinates)"
        let documents: [DocumentObservation.Container]
        do { documents = try await request.perform(on: image).map(\.document) } catch VisionError.requestCancelled, is CancellationError {
            throw ApplicationFailure(subject: subject, reason: .cancelled)
        } catch {
            throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
        }
        let tableRows: [[DocumentObservation.Container.Table.Cell]] = documents.flatMap(\.tables).flatMap(\.rows)
        let trailing: Set<NormalizedRect> = Set(
            tableRows.flatMap { (cells: [DocumentObservation.Container.Table.Cell]) -> [NormalizedRect] in
                let filled: [[RecognizedTextObservation]] = cells.map(\.content.text.lines).filter { (lines: [RecognizedTextObservation]) -> Bool in !lines.isEmpty }
                return filled.dropFirst().joined().map(\.boundingBox)
            }
        )
        let reach: Int = labels.map { (label: String) -> Int in label.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        let rows: [(text: String, box: NormalizedRect, trailing: Bool)] = documents.flatMap(\.text.lines).flatMap {
            (line: RecognizedTextObservation) -> [(text: String, box: NormalizedRect, trailing: Bool)] in
            let marked: Bool = trailing.contains(line.boundingBox)
            let matched: (candidate: Vision.RecognizedText, text: String, spans: [Range<String.Index>])? = line.topCandidates(request.textRecognitionOptions.maximumCandidateCount).lazy
                .map { (candidate: Vision.RecognizedText) -> (candidate: Vision.RecognizedText, text: String, spans: [Range<String.Index>]) in
                    let text: String = candidate.string
                    let words: [Substring] = text.split(whereSeparator: \.isWhitespace)
                    let spans: [Range<String.Index>] = words.indices
                        .flatMap { (first: Int) -> Zip2Sequence<Repeated<Int>, Range<Int>> in zip(repeatElement(first, count: reach), words.indices[first...]) }
                        .map { (first: Int, last: Int) -> Range<String.Index> in words[first].startIndex..<words[last].endIndex }
                        .filter { (span: Range<String.Index>) -> Bool in labels.contains(String(text[span])) }
                    return (candidate: candidate, text: text, spans: spans)
                }
                .first { (match: (candidate: Vision.RecognizedText, text: String, spans: [Range<String.Index>])) -> Bool in !match.spans.isEmpty }
            guard let matched else { return [(text: line.transcript, box: line.boundingBox, trailing: marked)] }
            return matched.spans
                .filter { (span: Range<String.Index>) -> Bool in
                    !matched.spans.contains { (other: Range<String.Index>) -> Bool in other != span && other.lowerBound <= span.lowerBound && span.upperBound <= other.upperBound }
                }
                .map { (span: Range<String.Index>) -> (text: String, box: NormalizedRect, trailing: Bool) in
                    (text: String(matched.text[span]), box: matched.candidate.boundingBox(for: span)?.boundingBox ?? line.boundingBox, trailing: marked)
                }
        }
        let pixels = CGSize(width: image.width, height: image.height)
        let contrasts: [Float] = try image.contrasts(in: rows.map { (row: (text: String, box: NormalizedRect, trailing: Bool)) -> CGRect in row.box.toImageCoordinates(pixels) })
        let full: CGFloat = NSColor.controlTextColor.alphaComponent
        let threshold: Float = (contrasts.max() ?? 0) * Float((full + NSColor.disabledControlTextColor.alphaComponent) / (2 * full))
        return Recognition(
            text: zip(rows, contrasts).map { (row: (text: String, box: NormalizedRect, trailing: Bool), contrast: Float) -> RecognizedText in
                RecognizedText(
                    text: row.text,
                    frame: row.box.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY),
                    enabled: contrast >= threshold,
                    trailing: row.trailing,
                )
            },
            barcodes: documents.flatMap(\.barcodes).map { (code: BarcodeObservation) -> RecognizedBarcode in
                RecognizedBarcode(
                    payload: code.payloadString,
                    symbology: code.symbology,
                    frame: code.boundingBox.toImageCoordinates(frame.size, origin: .upperLeft).offsetBy(dx: frame.minX, dy: frame.minY),
                )
            },
        )
    }
}

extension ApplicationSession {
    nonisolated func shareable() async throws(ApplicationFailure) -> SCShareableContent {
        let subject = "ScreenCaptureKit"
        await NSApplication.loadApplication()
        return try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) { () async throws(ApplicationFailure) -> SCShareableContent in
            do { return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) } catch is CancellationError {
                throw ApplicationFailure(subject: subject, reason: .cancelled)
            } catch {
                throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
            }
        }
    }

    nonisolated func still(_ ref: Int) async throws(ApplicationFailure) -> CGImage {
        do throws(PrivacyFailure) { try Permission.screenCapture.check() } catch { throw ApplicationFailure(subject: "screenshot", reason: .privacy(error)) }
        guard let plan = try await capturePlan(.element(ref: ref), showing: []).first else { throw ApplicationFailure(subject: "window ref \(ref)", reason: .absent) }
        return try await plan.get().capture(longestSide: nil)
    }

    nonisolated func capturePlan(_ source: CaptureSource, showing menus: [Container]) async throws(ApplicationFailure) -> [Result<CapturePlan, ApplicationFailure>] {
        let process: pid_t = instance.process.pid
        let rows: [CGWindowID: InstanceState.Window] = try Dictionary(InstanceState.Window.querySpaces(of: InstanceState.Window.all(.optionAll, of: process)).map { row in (row.number, row) }) {
            first,
            _ in first
        }
        let closed = ApplicationFailure(subject: "window", reason: .absent)
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), ApplicationFailure>] =
            switch (source, menus.isEmpty) {
                case (.windows(let numbers), _): numbers.map { number in rows[number].map { row in .success((row: row, crop: nil, subject: "\(row)")) } ?? .failure(closed) }
                case (.element(let ref), true):
                    [try await frame(of: ref)].map { element in
                        let row: InstanceState.Window? = element.window.flatMap { number in rows[number] }
                        return switch (element.window, row) {
                            case (_, .some(let row)): .success((row: row, crop: element.frame, subject: "element \(row)"))
                            case (.none, _): .success((row: nil, crop: element.frame, subject: "element \(SIMD2(element.frame.minX, element.frame.minY).coordinates)"))
                            case (.some, .none): .failure(closed)
                        }
                    }
                case (.element, false):
                    menus.map { menu in
                        let named: String = menu.title.map { title in "menu \(AttributeValue.Scalar.text(title))" } ?? "menu"
                        return menu.window.flatMap { window in rows[window] }.map { row in .success((row: row, crop: menu.frame, subject: named)) }
                            ?? .failure(ApplicationFailure(subject: named, reason: .absent))
                    }
                case (.region(let frame), _): [.success((row: nil, crop: frame, subject: "region \(SIMD2(frame.minX, frame.minY).coordinates)"))]
            }
        let parents: [CGWindowID: CGWindowID] = rows.compactMapValues(\.parent)
        let listed: Result<(windows: [SCWindow], displays: [SCDisplay]), ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
            guard targets.contains(where: { target in target.map { held in held.row?.onScreen ?? true } == .success(true) }) else { return ([], []) }
            let content: SCShareableContent = try await shareable()
            return (content.windows.filter { window in window.owningApplication?.processID == process }, content.displays)
        }
        return targets.map { target in
            Result { () throws(ApplicationFailure) -> CapturePlan in
                let (row, crop, subject) = try target.get()
                let bounds: CGRect = [row?.frame, crop].compactMap(\.self).reduce(CGRect.infinite) { area, bound in area.intersection(bound) }
                guard !bounds.isEmpty else { throw ApplicationFailure(subject: subject, reason: .outsideWindow) }
                let shown: (windows: [SCWindow], displays: [SCDisplay]) = try row?.onScreen == false ? ([], []) : listed.get()
                let named: SCWindow? = row.flatMap { row in shown.windows.first { window in window.windowID == row.number } }
                let floor: Int = named?.windowLayer ?? .min
                let joined: [SCWindow] = shown.windows.filter { window in
                    let descends: Bool = sequence(first: window.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains { number in number == row?.number }
                    return descends || (window.windowLayer > floor && crop?.intersects(window.frame) == true)
                }
                let windows: [SCWindow] = row == nil ? joined : named.map { named in [named] + joined } ?? []
                let area: CGRect = crop == nil ? joined.map(\.frame).reduce(bounds) { area, next in area.union(next) } : bounds
                let displays: [SCDisplay] = shown.displays.filter { display in display.frame.intersects(area) }
                if windows.isEmpty, row == nil {
                    let visible: CGRect = displays.map { display in area.intersection(display.frame) }.filter { rect in !rect.isEmpty }.reduce(CGRect.null) { acc, next in acc.union(next) }
                    guard !visible.isEmpty else { throw ApplicationFailure(subject: subject, reason: .absent) }
                    let density: Float = displays.map { display in SCContentFilter(display: display, excludingWindows: []).pointPixelScale }.max() ?? 1
                    return CapturePlan(content: .region(scale: density), frame: visible, subject: subject)
                }
                let filters: [SCContentFilter] =
                    switch (windows.first, row) {
                        case (.some(let only), _) where windows.count == 1: [SCContentFilter(desktopIndependentWindow: only)]
                        case (.some, _): displays.map { display in SCContentFilter(display: display, including: windows) }
                        case (.none, _): []
                    }
                let parts: [(filter: SCContentFilter, frame: CGRect)] = filters.map { filter in (filter, area.intersection(filter.contentRect)) }.filter { part in !part.frame.isEmpty }
                return switch (parts.first, row) {
                    case (.some(let part), _) where parts.count == 1:
                        CapturePlan(content: .composite(part.filter, windows: windows, displays: displays), frame: part.frame, subject: subject)
                    case (.some, _):
                        CapturePlan(content: .displays(parts, windows: windows), frame: parts.reduce(CGRect.null) { joint, part in joint.union(part.frame) }, subject: subject)
                    case (.none, .some(let row)) where row.shared: CapturePlan(content: .backingStore(row), frame: bounds, subject: subject)
                    case (.none, .some(let row)): throw ApplicationFailure(subject: "\(row)", reason: .closedToCapture)
                    case (.none, .none): throw ApplicationFailure(subject: subject, reason: .absent)
                }
            }
        }
    }

    package nonisolated func capture(
        _ source: CaptureSource,
        longestSide: LongestSide? = nil,
        annotations: [Annotation] = [],
        recognizeText: Bool = false,
    ) async throws(ApplicationFailure) -> (frames: [Result<Screenshot, ApplicationFailure>], restored: ApplicationFailure?) {
        do throws(PrivacyFailure) { try Permission.screenCapture.check() } catch { throw ApplicationFailure(subject: "screenshot", reason: .privacy(error)) }
        async let documents: [CGWindowID: URL] = self.documents()
        let targetLanguage: Locale.Language? = recognizeText ? await language : nil
        let (taken, activation, restored) = try await presenting(source.ref) {
            (menus: [Container]) async throws(ApplicationFailure) -> [Result<(image: CGImage, plan: CapturePlan, recognized: Recognition?), ApplicationFailure>] in
            var captured: [Result<(image: CGImage, plan: CapturePlan, recognized: Recognition?), ApplicationFailure>] = []
            for plan in try await capturePlan(source, showing: menus) {
                captured.append(
                    await Result { () async throws(ApplicationFailure) -> (image: CGImage, plan: CapturePlan, recognized: Recognition?) in
                        let planned: CapturePlan = try plan.get()
                        let raw: CGImage = try await planned.capture(longestSide: longestSide)
                        let recognized: Recognition? =
                            if let targetLanguage {
                                try await Screenshot.recognize(in: raw, frame: planned.frame, language: targetLanguage)
                            } else {
                                nil
                            }
                        return (try raw.draw(annotations, in: planned.frame), planned, recognized)
                    }
                )
            }
            return captured
        }
        let shown: [CGWindowID: URL] = await documents
        let shots: [Result<Screenshot, ApplicationFailure>] = taken.map { result in
            result.map { shot in
                Screenshot(
                    image: shot.image,
                    frame: shot.plan.frame,
                    windows: shot.plan.windows,
                    backingStore: shot.plan.backingStore,
                    document: shot.plan.windows.lazy.compactMap { number in shown[number] }.first,
                    activation: activation,
                    recognized: shot.recognized,
                )
            }
        }
        return (shots, restored)
    }

    nonisolated func recognizeText(
        in windows: [CGWindowID],
        labels: Set<String>,
    ) async throws(ApplicationFailure) -> [CGWindowID: [RecognizedText]] {
        guard !windows.isEmpty else { return [:] }
        let captured = try await capture(.windows(numbers: windows)).frames
        var shots: [(window: CGWindowID, screenshot: Screenshot)] = []
        for (window, result) in zip(windows, captured) {
            switch result {
                case .success(let screenshot): shots.append((window, screenshot))
                case .failure(let failure) where failure.reason.is(\.absent) || failure.reason.is(\.noBackingStore): continue
                case .failure(let failure): throw failure
            }
        }
        let targetLanguage = await language
        return try await withTaskGroup(of: (CGWindowID, Result<[RecognizedText], ApplicationFailure>).self) { group -> Result<[CGWindowID: [RecognizedText]], ApplicationFailure> in
            for (window, screenshot) in shots {
                group.addTask {
                    (
                        window,
                        await Result { () async throws(ApplicationFailure) in
                            try await Screenshot.recognize(in: screenshot.image, frame: screenshot.frame, language: targetLanguage, labels: labels).text
                        },
                    )
                }
            }
            var found: [CGWindowID: [RecognizedText]] = [:]
            for await (window, result) in group {
                switch result {
                    case .success(let lines): found[window] = lines
                    case .failure(let failure):
                        group.cancelAll()
                        return .failure(failure)
                }
            }
            return .success(found)
        }
        .get()
    }
}
