internal import Algorithms
internal import Applications
internal import CasePaths
internal import Concurrency
package import CoreGraphics
internal import Encoding
internal import Errors
internal import Foundation
internal import Imaging
internal import Privacy
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package struct Capture: Encodable, Sendable {
    // --- [TYPES]

    @CasePathable @TaggedDecodable package enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: Int)
        case region(frame: CGRect)
    }

    package struct LongestSide: RawRepresentable, Decodable, Sendable {
        package let rawValue: Int

        package init?(rawValue: Int) { try? self.init(admitted: (1...Int.max).admitting(rawValue)) }

        private init(admitted: Int) { rawValue = admitted }
    }

    struct Annotation: Decodable, Sendable {
        let frame: CGRect
        let label: String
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

    let image: CGImage
    let frame: CGRect
    let windows: [CGWindowID]
    var backingStore = false
    var document: URL?
    var activation: ApplicationSession.ActivationState?
    var recognized: Recognition?

    // --- [CODING]

    package func encode(to encoder: any Encoder) throws {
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

    static func scale(_ data: Data, longestSide: LongestSide) async throws(DomainError<AutomationReason>) -> CGImage {
        try await DomainError<AutomationReason>.catching { try await ImageThumbnail.data(data).decode(maximumPixelDimension: longestSide.rawValue) }
    }

    static func png(of image: CGImage) throws(DomainError<AutomationReason>) -> Data { try DomainError<AutomationReason>.catching { try image.encodedData() } }

    // --- [SCREEN]

    static func screen(longestSide: LongestSide?) async throws(DomainError<AutomationReason>) -> [Result<Self, DomainError<AutomationReason>>] {
        try await granted("screenshot") { () async throws(DomainError<AutomationReason>) in
            let connection: ServerConnection = try DomainError<AutomationReason>.catching { try ServerConnection() }
            let content: SCShareableContent = try await CapturePlan.shareable()
            let plans: [CapturePlan] = content.displays.map { display in
                let filter = SCContentFilter(display: display, excludingWindows: [])
                return CapturePlan(
                    content: .filter(filter, displays: [display], density: filter.pointPixelScale), frame: display.frame,
                    windows: content.windows.filter { window in window.frame.intersects(display.frame) }.map(\.windowID), subject: "display \(display.displayID)", connection: connection)
            }
            return await plans.concurrentMap { plan in
                await Result { () async throws(DomainError<AutomationReason>) -> Self in Self(image: try await plan.capture(longestSide: longestSide), frame: plan.frame, windows: plan.windows) }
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
            try await capturePlan(.element(ref: ref), showing: hasOpenMenus())[0].get().capture(longestSide: nil)
        }
    }

    func capture(
        _ source: Capture.Source, longestSide: Capture.LongestSide? = nil, annotations: [Capture.Annotation] = [], recognizeText: Bool = false
    ) async throws(DomainError<AutomationReason>) -> (
        frames: [Result<Capture, DomainError<AutomationReason>>], activation: ApplicationSession.ActivationState?, restored: DomainError<AutomationReason>?
    ) {
        try await Capture.granted("capture of \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
            let reading: Locale.Language? = recognizeText ? language : nil
            let menus: Bool = hasOpenMenus()
            let (shots, activation, restored) = try await presenting(source[case: \.element].map { ref in [ref] } ?? []) { _ async throws(DomainError<AutomationReason>) in
                await capturePlan(source, showing: menus).concurrentMap { entry in
                    await Result { () async throws(DomainError<AutomationReason>) -> (image: CGImage, plan: CapturePlan) in
                        let plan = try entry.get()
                        return (try await plan.capture(longestSide: reading == nil ? longestSide : nil), plan)
                    }
                }
            }
            let shown: [CGWindowID: URL] = documents()
            let frames: [Result<Capture, DomainError<AutomationReason>>] = await shots.concurrentMap { shot in
                await Result { () async throws(DomainError<AutomationReason>) -> Capture in
                    let (raw, plan) = try shot.get()
                    let sized: CGImage =
                        switch (reading, longestSide) {
                        case (.some, let side?): try DomainError<AutomationReason>.catching { try raw.scaled(longestSide: side.rawValue, using: CapturePlan.imagingQueue?.ciContext) }
                        case (nil, _), (.some, nil): raw
                        }
                    let recognized: Recognition? =
                        switch reading {
                        case let language?:
                            try await Recognition.recognize(in: raw, frame: plan.frame, language: language, purpose: .capture(delivered: CGSize(width: sized.width, height: sized.height)))
                        case nil: nil
                        }
                    return Capture(
                        image: try sized.annotated(with: annotations, in: plan.frame), frame: plan.frame, windows: plan.windows, backingStore: plan.content.is(\.backingStore),
                        document: plan.windows.firstNonNil { number in shown[number] }, activation: activation, recognized: recognized)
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
                        return try await Recognition.recognize(in: plan.capture(longestSide: nil), frame: plan.frame, language: language, purpose: .labels(labels)).text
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
