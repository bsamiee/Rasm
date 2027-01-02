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
@unsafe @preconcurrency internal import ScreenCaptureKit
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct PositiveInteger: RawRepresentable, Decodable, Hashable, Sendable {
    public let rawValue: Int

    public init?(rawValue: Int) {
        switch rawValue {
        case 1...: self.rawValue = rawValue
        case _: return nil
        }
    }
}

public struct Capture: Encodable, Sendable {
    @CasePathable @dynamicMemberLookup @TaggedDecodable public enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: ElementReference)
        case region(frame: CGRect, window: CGWindowID? = nil)
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Annotation: Decodable, Sendable {
        public let frame: CGRect
        public let label: String
        public let window: CGWindowID?
    }

    struct Image: Encodable, Sendable {
        let png: Data
        let width: Int
        let height: Int

        init(_ image: CGImage) throws(AutomationError) { (png, width, height) = try (Capture.png(of: image), image.width, image.height) }
    }

    private enum CodingKeys: CodingKey {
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
    public internal(set) var generatedNames: Result<[GeneratedLabel], AutomationError>?

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try Image(image).encode(to: encoder)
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

    static func scale(_ data: Data, longestSide: PositiveInteger) async throws(AutomationError) -> CGImage {
        try await AutomationError.catching { try await ImageSource.data(data).decode(longestSide: longestSide.rawValue) }
    }

    static func png(of image: CGImage) throws(AutomationError) -> Data { try AutomationError.catching { try image.encoded() } }

    public static func screen(_ options: CaptureOptions = CaptureOptions(ignoresShadows: false)) async throws(AutomationError) -> [Result<Self, AutomationError>] {
        _ = try await AutomationError.catching { try await LoginSession.require() }
        try await requireAccess()
        let content = try await CapturePlan.shareable()
        let listed = content.windows
        return await content.displays.concurrentMap { display in
            await Result { () async throws(AutomationError) -> Self in
                let frame = display.frame
                var options = options
                options.scale = options.scale ?? CGFloat(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
                let windows = listed.compactMap { window in window.frame.intersection(frame).isFiniteNonEmpty ? window.windowID : nil }
                let image = try await AutomationError.catching { [options] in try await CaptureService.captureScreen(frame, options: options).image }
                return Self(image: image, frame: frame, windows: windows)
            }
        }
    }

    static func requireAccess() async throws(AutomationError) {
        do throws(WindowServerError) { try await CaptureScheduler.shared.requireAccess() } catch .privacy(.notDetermined) {
            try await Permission.request([.screenCapture]).first.map(AutomationError.privacy)?.raise()
        } catch { throw AutomationError(error) }
        try AutomationError.checkCancellation()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func capture(
        _ source: Capture.Source, options: CaptureOptions = .init(), annotations: [Capture.Annotation] = [], annotationStyle: Capture.AnnotationStyle = .standard, recognizeText: Bool = false,
        nameControls: Bool = false, labelPolicy: GeneratedLabel.Policy = .standard
    ) async throws(AutomationError) -> (frames: [Result<Capture, AutomationError>], activation: ApplicationSession.ActivationState?, restored: AutomationError?) {
        try await requireCaptureAccess()
        let spoken: Locale.Language = language
        let needsEveryPixel = recognizeText || nameControls
        var whole = options
        whole.longestSide = needsEveryPixel ? nil : options.longestSide
        let (unique, offsets): (Capture.Source, [Int]?) =
            switch source.windowOrder {
            case let order? where order.numbers.count < order.offsets.count: (.windows(numbers: order.numbers), order.offsets)
            case .some, nil: (source, nil)
            }
        let (shots, activation, restored) = try await withCaptureSource(unique) {
            let targets = await capturePlan(unique, showing: true).map { entry in entry.map { plan in (plan, nameControls ? unlabeledControls(in: plan.windows) : []) } }
            return await targets.concurrentMap { [whole] entry in
                await Result { () async throws(AutomationError) in
                    let (plan, controls) = try entry.get()
                    return (shot: try await plan.capture(whole), windows: plan.windows, controls: controls)
                }
            }
        }
        let shown: [CGWindowID: URL] = documents()
        let recognitionPolicy = policy.recognition
        let frames: [Result<Capture, AutomationError>] = await shots.concurrentMap { shot in
            await Result { () async throws(AutomationError) -> Capture in
                let (captured, windows, controls) = try shot.get()
                let raw = captured.image
                let sized: CGImage =
                    switch (options.longestSide, needsEveryPixel) {
                    case (let side?, true): try await AutomationError.catching { try await raw.scaled(longestSide: side, using: CapturePlan.imageContext) }
                    case (.some, false), (nil, _): raw
                    }
                try await self.requireOpen()
                let purpose = Recognition.Purpose.capture(delivered: CGSize(width: sized.width, height: sized.height))
                let recognized = try await recognizeText ? Recognition.recognize(in: raw, frame: captured.frame, language: spoken, purpose: purpose, policy: recognitionPolicy) : nil
                let names =
                    nameControls
                    ? await Result { () async throws(AutomationError) in
                        try await GeneratedLabel.labels(for: controls, in: raw, showing: captured.frame, language: spoken, policy: labelPolicy, session: self)
                    } : nil
                return Capture(
                    image: try sized.annotated(with: annotations, in: captured.frame, windows: windows, style: annotationStyle), frame: captured.frame, windows: windows,
                    backingStore: captured.backingStore, document: windows.firstNonNil { number in shown[number] }, activation: activation, recognized: recognized, generatedNames: names)
            }
        }
        return (offsets?.map { frames[$0] } ?? frames, activation, restored)
    }

    func still(_ source: Capture.Source) async throws(AutomationError) -> CGImage {
        try await Capture.requireAccess()
        let plan = try (await capturePlan(source, showing: false).first ?? .failure(.absent)).get()
        return try await plan.capture().image
    }

    func requireCaptureAccess() async throws(AutomationError) {
        try requireOpen()
        _ = try await AutomationError.catching { try await LoginSession.require() }
        try await Capture.requireAccess()
    }

    func withCaptureSource<Value>(
        _ source: Capture.Source, _ work: () async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        switch source {
        case .element(.control(let ref)) where requiresMenuPresentation(for: ref):
            try await presenting([ref], foreground: nil, validating: true) { _, _ async throws(AutomationError) in try await work() }
        case .element, .windows, .region: (try await work(), nil, nil)
        }
    }

    func recognizeText(in windows: [CGWindowID], labels: Set<String>) async throws(AutomationError) -> [CGWindowID: [RecognizedText]] {
        let windows = Array(windows.uniqued())
        return try await windows.isEmpty ? [:] : recognizeLabels(labels, in: windows)
    }

    private func recognizeLabels(_ labels: Set<String>, in windows: [CGWindowID]) async throws(AutomationError) -> [CGWindowID: [RecognizedText]] {
        try await Capture.requireAccess()
        let (language, recognitionPolicy) = (self.language, policy.recognition)
        let reads = await capturePlan(.windows(numbers: windows), showing: false).concurrentMap { entry in
            await Result { () async throws(AutomationError) -> [RecognizedText] in
                let shot = try await entry.get().capture()
                try await self.requireOpen()
                return try await Recognition.recognize(in: shot.image, frame: shot.frame, language: language, purpose: .labels(labels), policy: recognitionPolicy).text
            }
        }
        let recognized = try zip(windows, reads).map { window, lines throws(AutomationError) -> (CGWindowID, [RecognizedText])? in
            do throws(AutomationError) { return (window, try lines.get()) } catch .absent, .noBackingStore { return nil }
        }
        return Dictionary(uniqueKeysWithValues: recognized.lazy.compacted())
    }
}

extension Collection { var nonEmpty: Self? { isEmpty ? nil : self } }
