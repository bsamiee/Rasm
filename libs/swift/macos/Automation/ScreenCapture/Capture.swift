internal import Algorithms
public import CasePaths
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
internal import Imaging
internal import MemberwiseInit
internal import Privacy
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct Capture: Encodable, Sendable {
    @CasePathable @dynamicMemberLookup @TaggedDecodable public enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: ElementReference)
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

    @MemberwiseInit(.public) public struct Annotation: Decodable, Sendable {
        public let frame: CGRect
        public let label: String
    }

    struct Milliseconds: Decodable, Sendable {
        let duration: Duration

        init(from decoder: any Decoder) throws(any Error) { duration = .milliseconds(try decoder.decode(within: Double.leastNonzeroMagnitude...(Duration.seconds(Int64.max) / .milliseconds(1)))) }
    }

    @TaggedDecodable enum Mode: Sendable {
        case still(annotations: [Capture.Annotation], text: Bool?, names: Bool?)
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
        case generatedNames
    }

    public let image: CGImage
    public let frame: CGRect
    public let windows: [CGWindowID]
    public internal(set) var backingStore = false
    public internal(set) var document: URL?
    public internal(set) var activation: ApplicationSession.ActivationState?
    public internal(set) var recognized: Recognition?
    public internal(set) var generatedNames: Result<[PictureName], AutomationError>?

    public func encode(to encoder: any Encoder) throws(any Error) {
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
        try fields.encodeIfPresent(generatedNames, forKey: .generatedNames)
    }

    public static func scale(_ data: Data, longestSide: LongestSide) async throws(AutomationError) -> CGImage {
        try await AutomationError.catching { try await ImageSource.data(data).decode(maximumPixelDimension: longestSide.rawValue) }
    }

    public static func png(of image: CGImage) throws(AutomationError) -> Data { try AutomationError.catching { try image.encoded() } }

    public static func screen(longestSide: LongestSide? = nil) async throws(AutomationError) -> [Result<Self, AutomationError>] {
        try await LoginSession.require()
        return try await granted { () async throws(AutomationError) in
            let content: SCShareableContent = try await CapturePlan.shareable()
            return await content.displays.concurrentMap { display in
                await Result { () async throws(AutomationError) -> Self in
                    let scale = CGFloat(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
                    let windows = content.windows.filter { window in window.frame.intersects(display.frame) }.map(\.windowID)
                    let image = try await AutomationError.catching {
                        try await CaptureService.captureScreen(display.frame, options: CaptureOptions(scale: scale, longestSide: longestSide?.rawValue, ignoresShadows: false)).image
                    }
                    return Self(image: image, frame: display.frame, windows: windows)
                }
            }
        }
    }

    static func granted<Value>(_ work: () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        do throws(WindowServerError) {
            try await CaptureTurns.shared.requireAccess()
        } catch {
            switch error {
            case .privacy(.notDetermined):
                switch await Permission.request([.screenCapture]).first {
                case let failure?: throw .privacy(failure)
                case nil: break
                }
            default: throw AutomationError(error)
            }
        }
        try AutomationError.checkCancellation()
        return try await work()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func capture(
        _ source: Capture.Source, longestSide: Capture.LongestSide? = nil, annotations: [Capture.Annotation] = [], annotationStyle: Capture.AnnotationStyle = .standard, recognizeText: Bool = false,
        nameControls: Bool = false
    ) async throws(AutomationError) -> (frames: [Result<Capture, AutomationError>], activation: ApplicationSession.ActivationState?, restored: AutomationError?) {
        try requireOpen()
        try await LoginSession.require()
        return try await Capture.granted { () async throws(AutomationError) in
            let spoken: Locale.Language = language
            let readsPixels = recognizeText || nameControls
            let captureSide = readsPixels ? nil : longestSide
            let (shots, activation, restored) = try await withCaptureSource(source) {
                let targets = await capturePlan(source, showing: true).map { entry in entry.map { plan in (plan, nameControls ? namelessPictures(in: plan.windows) : nil) } }
                return await targets.concurrentMap { entry in
                    await Result { () async throws(AutomationError) in
                        let (plan, pictures) = try entry.get()
                        return (shot: try await plan.capture(longestSide: captureSide), windows: plan.windows, pictures: pictures)
                    }
                }
            }
            let shown: [CGWindowID: URL] = documents()
            let recognitionPolicy = policy.recognition
            let frames: [Result<Capture, AutomationError>] = await shots.concurrentMap { shot in
                await Result { () async throws(AutomationError) -> Capture in
                    let (captured, windows, pictures) = try shot.get()
                    let raw = captured.image
                    let sized: CGImage =
                        switch (readsPixels, longestSide) {
                        case (true, let side?): try await AutomationError.catching { try await raw.scaled(longestSide: side.rawValue, using: CapturePlan.imageContext) }
                        case (false, _), (true, nil): raw
                        }
                    let recognized: Recognition? =
                        switch recognizeText {
                        case true:
                            try await Recognition.recognize(
                                in: raw, frame: captured.frame, language: spoken, purpose: .capture(delivered: CGSize(width: sized.width, height: sized.height)), policy: recognitionPolicy)
                        case false: nil
                        }
                    let names: Result<[PictureName], AutomationError>? =
                        switch pictures {
                        case let pictures?: await Result { () async throws(AutomationError) in try await PictureName.names(of: pictures, in: raw, showing: captured.frame, language: spoken) }
                        case nil: nil
                        }
                    return Capture(
                        image: try sized.annotated(with: annotations, in: captured.frame, style: annotationStyle), frame: captured.frame, windows: windows, backingStore: captured.backingStore,
                        document: windows.firstNonNil { number in shown[number] }, activation: activation, recognized: recognized, generatedNames: names)
                }
            }
            return (frames, activation, restored)
        }
    }

    func still(_ source: Capture.Source) async throws(AutomationError) -> CGImage {
        try await Capture.granted { () async throws(AutomationError) in
            let plan = try (await capturePlan(source, showing: false).first ?? .failure(.absent)).get()
            return try await plan.capture(longestSide: nil).image
        }
    }

    func withCaptureSource<Value>(
        _ source: Capture.Source, _ work: () async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        switch source {
        case .element(.control(let ref)) where requiresMenuPresentation(for: ref):
            try await presenting([ref], foreground: nil, validating: true) { _ async throws(AutomationError) in try await work() }
        default: (try await work(), nil, nil)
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
                case .failure(let error) where error == .absent || error == .noBackingStore: nil
                case .failure(let error): throw error
                }
            }.compactMap(\.self)
        ) { first, _ in first }
    }
}

extension ClosedRange {
    func admitting(_ value: Bound, at codingPath: [any CodingKey] = []) throws(DecodingError) -> Bound {
        switch contains(value) {
        case true: value
        case false: throw .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "\(value) lies outside \(self)"))
        }
    }
}

extension Decoder { func decode<Value: Decodable & Comparable>(within bounds: ClosedRange<Value>) throws(any Error) -> Value { try bounds.admitting(Value(from: self), at: codingPath) } }

extension Collection { fileprivate var nonEmpty: Self? { isEmpty ? nil : self } }
