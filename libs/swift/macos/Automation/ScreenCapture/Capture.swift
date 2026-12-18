internal import Algorithms
public import CasePaths
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
internal import Privacy
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct Capture: Encodable, Sendable {
    // --- [TYPES]

    @CasePathable @TaggedDecodable public enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: Int)
        case region(frame: CGRect, window: CGWindowID? = nil)
    }

    public struct LongestSide: RawRepresentable, Decodable, Sendable {
        public let rawValue: Int

        public init?(rawValue: Int) {
            switch rawValue {
            case 1...: self.rawValue = rawValue
            default: return nil
            }
        }
    }

    public struct Annotation: Decodable, Sendable {
        public let frame: CGRect
        public let label: String

        public init(frame: CGRect, label: String) { (self.frame, self.label) = (frame, label) }
    }

    struct Milliseconds: Decodable, Sendable {
        let duration: Duration

        init(from decoder: any Decoder) throws(DecodingError) { duration = .milliseconds(try decoder.decode(within: Double.leastNonzeroMagnitude...(Duration.seconds(Int64.max) / .milliseconds(1)))) }
    }

    @TaggedDecodable enum Mode: Sendable {
        case still(annotations: [Capture.Annotation], text: Bool?)
        case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Capture.Milliseconds, movie: URL?)
    }

    private enum CodingKeys: CodingKey {
        case png
        case width
        case height
        case frame
        case windows
        case backingStore
        case document
        case activation
        case text
        case barcodes
        case tables
    }

    // --- [STATE]

    public let image: CGImage
    public let frame: CGRect
    public let windows: [CGWindowID]
    public internal(set) var backingStore = false
    public internal(set) var document: URL?
    public internal(set) var activation: ApplicationSession.ActivationState?
    public internal(set) var recognized: Recognition?

    // --- [CODING]

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(Self.png(of: image), forKey: .png)
            try fields.encode(image.width, forKey: .width)
            try fields.encode(image.height, forKey: .height)
            try fields.encode(frame, forKey: .frame)
            try fields.encode(windows, forKey: .windows)
            try fields.encode(backingStore, forKey: .backingStore)
            try fields.encodeIfPresent(document, forKey: .document)
            try fields.encodeIfPresent(activation, forKey: .activation)
            try fields.encodeIfPresent(recognized?.text.nonEmpty, forKey: .text)
            try fields.encodeIfPresent(recognized?.barcodes.nonEmpty, forKey: .barcodes)
            try fields.encodeIfPresent(recognized?.tables.nonEmpty, forKey: .tables)
        }
    }

    // --- [IMAGES]

    public static func scale(_ data: Data, longestSide: LongestSide) async throws(AutomationError) -> CGImage {
        try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(RenderingError) in try await ImageThumbnail.data(data).decode(maximumPixelDimension: longestSide.rawValue)
        }
    }

    public static func png(of image: CGImage) throws(AutomationError) -> Data { try AutomationError.catching(as: AutomationError.Reason.init) { () throws(RenderingError) in try image.encodedData() } }

    // --- [SCREEN]

    public static func screen(longestSide: LongestSide? = nil) async throws(AutomationError) -> [Result<Self, AutomationError>] {
        try LoginSession.require()
        return try await granted { () async throws(AutomationError) in
            let content: SCShareableContent = try await CapturePlan.shareable()
            return await content.displays.concurrentMap { display in
                await Result { () async throws(AutomationError) -> Self in
                    let scale = CGFloat(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
                    let windows = content.windows.filter { window in window.frame.intersects(display.frame) }.map(\.windowID)
                    let image = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                        try await CaptureService.captureScreen(display.frame, scale: scale, longestSide: longestSide?.rawValue)
                    }
                    return Self(image: image, frame: display.frame, windows: windows)
                }
            }
        }
    }

    static func granted<Value>(_ work: () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        switch Permission.screenCapture.missing {
        case let missing?: throw .init(missing)
        case nil: try await work()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func still(_ source: Capture.Source) async throws(AutomationError) -> CGImage {
        try await Capture.granted { () async throws(AutomationError) in
            let plan = try (await capturePlan(source, showing: hasOpenMenus()).first ?? .failure(.init(.absent))).get()
            return try await plan.capture(longestSide: nil).image
        }
    }

    public func capture(
        _ source: Capture.Source, longestSide: Capture.LongestSide? = nil, annotations: [Capture.Annotation] = [], annotationStyle: Capture.AnnotationStyle = .standard, recognizeText: Bool = false
    ) async throws(AutomationError) -> (frames: [Result<Capture, AutomationError>], activation: ApplicationSession.ActivationState?, restored: AutomationError?) {
        try requireOpen()
        try LoginSession.require()
        return try await Capture.granted { () async throws(AutomationError) in
            let reading: Locale.Language? = recognizeText ? language : nil
            let menus: Bool = hasOpenMenus()
            let (shots, activation, restored) = try await presenting(source[case: \.element].map { ref in [ref] } ?? [], foreground: nil) { _ async in
                await capturePlan(source, showing: menus).concurrentMap { entry in
                    await Result { () async throws(AutomationError) in
                        let plan = try entry.get()
                        return (shot: try await plan.capture(longestSide: reading == nil ? longestSide : nil), windows: plan.windows)
                    }
                }
            }
            let shown: [CGWindowID: URL] = documents()
            let recognitionPolicy = policy.recognition
            let frames: [Result<Capture, AutomationError>] = await shots.concurrentMap { shot in
                await Result { () async throws(AutomationError) -> Capture in
                    let (captured, windows) = try shot.get()
                    let raw = captured.image
                    let sized: CGImage =
                        switch (reading, longestSide) {
                        case (.some, let side?):
                            try AutomationError.catching(as: AutomationError.Reason.init) { () throws(RenderingError) in try raw.scaled(longestSide: side.rawValue, using: CapturePlan.imageContext) }
                        case (nil, _), (.some, nil): raw
                        }
                    let recognized: Recognition? =
                        switch reading {
                        case let language?:
                            try await Recognition.recognize(
                                in: raw, frame: captured.frame, language: language, purpose: .capture(delivered: CGSize(width: sized.width, height: sized.height)), policy: recognitionPolicy)
                        case nil: nil
                        }
                    return Capture(
                        image: try sized.annotated(with: annotations, in: captured.frame, style: annotationStyle), frame: captured.frame, windows: windows, backingStore: captured.backingStore,
                        document: windows.firstNonNil { number in shown[number] }, activation: activation, recognized: recognized)
                }
            }
            return (frames, activation, restored)
        }
    }

    func recognizeText(in windows: [CGWindowID], labels: Set<String>) async throws(AutomationError) -> [CGWindowID: [RecognizedText]] {
        let language = self.language
        let recognitionPolicy = policy.recognition
        let reads: [Result<[RecognizedText], AutomationError>] =
            try await windows.isEmpty
            ? []
            : Capture.granted {
                await capturePlan(.windows(numbers: windows), showing: false).concurrentMap { entry in
                    await Result { () async throws(AutomationError) -> [RecognizedText] in
                        let plan = try entry.get()
                        let shot = try await plan.capture(longestSide: nil)
                        return try await Recognition.recognize(in: shot.image, frame: shot.frame, language: language, purpose: .labels(labels), policy: recognitionPolicy).text
                    }
                }
            }
        return try Dictionary(
            zip(windows, reads).map { window, lines throws(AutomationError) -> (CGWindowID, [RecognizedText])? in
                switch lines {
                case .success(let text): (window, text)
                case .failure(let error) where error.reason == .absent || error.reason == .noBackingStore: nil
                case .failure(let error): throw error
                }
            }.compactMap(\.self)
        ) { first, _ in first }
    }
}

extension ClosedRange {
    func admitting(_ value: Bound, at codingPath: [any CodingKey] = []) throws(DecodingError) -> Bound {
        switch contains(value) ? value : nil {
        case let admitted?: admitted
        case nil: throw .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "\(value) lies outside \(self)"))
        }
    }
}

extension Decoder {
    func decode<Value: Decodable & Comparable>(within bounds: ClosedRange<Value>) throws(DecodingError) -> Value {
        try bounds.admitting(DecodingError.converting(at: codingPath) { try Value(from: self) }, at: codingPath)
    }
}

extension Collection { fileprivate var nonEmpty: Self? { isEmpty ? nil : self } }
