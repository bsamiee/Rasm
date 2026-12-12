internal import Algorithms
internal import Applications
public import CasePaths
internal import Concurrency
public import CoreGraphics
internal import Desktop
public import Encoding
public import Foundation
internal import Rendering
internal import WindowServer
@unsafe @preconcurrency internal import ScreenCaptureKit

// --- [MODELS] --------------------------------------------------------------------------

public struct Capture: Encodable, Sendable {
    // --- [TYPES]

    @CasePathable @TaggedDecodable public enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: Int)
        case region(frame: CGRect)
    }

    public struct LongestSide: RawRepresentable, Decodable, Sendable {
        public let rawValue: Int

        public init?(rawValue: Int) { try? self.init(admitted: (1...Int.max).admitting(rawValue)) }

        private init(admitted: Int) { rawValue = admitted }
    }

    public struct Annotation: Decodable, Sendable {
        public let frame: CGRect
        public let label: String

        public init(frame: CGRect, label: String) { (self.frame, self.label) = (frame, label) }
    }

    struct Milliseconds: Decodable, Sendable {
        let duration: Duration

        init(from decoder: any Decoder) throws { duration = .milliseconds(try decoder.decode(within: Double.leastNonzeroMagnitude...(Duration.seconds(Int64.max) / .milliseconds(1)))) }
    }

    @TaggedDecodable enum Mode: Sendable {
        case still(annotations: [Capture.Annotation], text: Bool?)
        case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Capture.Milliseconds, movie: URL?)
    }

    private enum CodingKeys: CodingKey { case png, width, height, frame, windows, backingStore, document, activation, text, barcodes, tables }

    // --- [STATE]

    public let image: CGImage
    public let frame: CGRect
    public let windows: [CGWindowID]
    public internal(set) var backingStore = false
    public internal(set) var document: URL?
    public internal(set) var activation: ApplicationSession.ActivationState?
    public internal(set) var recognized: Recognition?

    // --- [CODING]

    public func encode(to encoder: any Encoder) throws {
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

    // --- [IMAGES]

    public static func scale(_ data: Data, longestSide: LongestSide) async throws(DomainError<AutomationReason>) -> CGImage {
        try await DomainError<AutomationReason>.catching { try await ImageThumbnail.data(data).decode(maximumPixelDimension: longestSide.rawValue) }
    }

    public static func png(of image: CGImage) throws(DomainError<AutomationReason>) -> Data { try DomainError<AutomationReason>.catching { try image.encodedData() } }

    // --- [SCREEN]

    public static func screen(longestSide: LongestSide? = nil) async throws(DomainError<AutomationReason>) -> [Result<Self, DomainError<AutomationReason>>] {
        try LoginSession.require("capture")
        return try await granted("screenshot") { () async throws(DomainError<AutomationReason>) in
            let content: SCShareableContent = try await CapturePlan.shareable()
            return await content.displays.concurrentMap { display in
                await Result { () async throws(DomainError<AutomationReason>) -> Self in
                    let scale = CGFloat(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
                    let windows = content.windows.filter { window in window.frame.intersects(display.frame) }.map(\.windowID)
                    let image = try await DomainError<AutomationReason>.catching {
                        try await CaptureService.captureScreen(display.frame, scale: scale, longestSide: longestSide?.rawValue, subject: "display \(display.displayID)")
                    }
                    return Self(image: image, frame: display.frame, windows: windows)
                }
            }
        }
    }

    static func granted<Value>(_ subject: @autoclosure () -> String, _ work: () async throws(DomainError<AutomationReason>) -> Value) async throws(DomainError<AutomationReason>) -> Value {
        switch Permission.screenCapture.missing {
        case let missing?: throw .init(subject: subject(), reason: .privacy(missing))
        case nil: try await work()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func still(_ ref: Int) async throws(DomainError<AutomationReason>) -> CGImage {
        try await Capture.granted("still of element ref \(ref)") { () async throws(DomainError<AutomationReason>) in
            let subject = "element ref \(ref)"
            let plan = try (await capturePlan(.element(ref: ref), showing: hasOpenMenus()).first ?? .failure(.init(subject: subject, reason: .absent))).get()
            return try await plan.capture(longestSide: nil).image
        }
    }

    public func capture(
        _ source: Capture.Source, longestSide: Capture.LongestSide? = nil, annotations: [Capture.Annotation] = [], recognizeText: Bool = false
    ) async throws(DomainError<AutomationReason>) -> (
        frames: [Result<Capture, DomainError<AutomationReason>>], activation: ApplicationSession.ActivationState?, restored: DomainError<AutomationReason>?
    ) {
        try requireOpen()
        try LoginSession.require("capture")
        return try await Capture.granted("capture of \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
            let reading: Locale.Language? = recognizeText ? language : nil
            let menus: Bool = hasOpenMenus()
            let (shots, activation, restored) = try await presenting(source[case: \.element].map { ref in [ref] } ?? []) { _ async throws(DomainError<AutomationReason>) in
                await capturePlan(source, showing: menus).concurrentMap { entry in
                    await Result { () async throws(DomainError<AutomationReason>) in
                        let plan = try entry.get()
                        return (shot: try await plan.capture(longestSide: reading == nil ? longestSide : nil), windows: plan.windows)
                    }
                }
            }
            let shown: [CGWindowID: URL] = documents()
            let frames: [Result<Capture, DomainError<AutomationReason>>] = await shots.concurrentMap { shot in
                await Result { () async throws(DomainError<AutomationReason>) -> Capture in
                    let (captured, windows) = try shot.get()
                    let raw = captured.image
                    let sized: CGImage =
                        switch (reading, longestSide) {
                        case (.some, let side?): try DomainError<AutomationReason>.catching { try raw.scaled(longestSide: side.rawValue, using: CapturePlan.imagingQueue?.ciContext) }
                        case (nil, _), (.some, nil): raw
                        }
                    let recognized: Recognition? =
                        switch reading {
                        case let language?:
                            try await Recognition.recognize(in: raw, frame: captured.frame, language: language, purpose: .capture(delivered: CGSize(width: sized.width, height: sized.height)))
                        case nil: nil
                        }
                    return Capture(
                        image: try sized.annotated(with: annotations, in: captured.frame), frame: captured.frame, windows: windows, backingStore: captured.backingStore,
                        document: windows.firstNonNil { number in shown[number] }, activation: activation, recognized: recognized)
                }
            }
            return (frames, activation, restored)
        }
    }

    func recognizeText(in windows: [CGWindowID], labels: Set<String>) async throws(DomainError<AutomationReason>) -> [CGWindowID: [RecognizedText]] {
        let language = self.language
        let reads: [Result<[RecognizedText], DomainError<AutomationReason>>] =
            try await windows.isEmpty
            ? []
            : Capture.granted("recognize text in \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
                await capturePlan(.windows(numbers: windows), showing: false).concurrentMap { entry in
                    await Result { () async throws(DomainError<AutomationReason>) -> [RecognizedText] in
                        let plan = try entry.get()
                        let shot = try await plan.capture(longestSide: nil)
                        return try await Recognition.recognize(in: shot.image, frame: shot.frame, language: language, purpose: .labels(labels)).text
                    }
                }
            }
        return try Dictionary(
            zip(windows, reads).map { window, lines throws(DomainError<AutomationReason>) -> (CGWindowID, [RecognizedText])? in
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

extension Decoder { func decode<Value: Decodable & Comparable>(within bounds: ClosedRange<Value>) throws -> Value { try bounds.admitting(Value(from: self), at: codingPath) } }

extension Collection { fileprivate var nonEmpty: Self? { isEmpty ? nil : self } }
