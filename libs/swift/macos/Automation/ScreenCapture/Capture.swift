internal import Algorithms
internal import Applications
internal import CasePaths
internal import Concurrency
package import CoreGraphics
internal import Encoding
package import Errors
package import Foundation
internal import Imaging
internal import ImageIO
internal import Privacy
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package struct Capture: Encodable, Sendable {
    // --- [TYPES]

    @CasePathable @TaggedDecodable package enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: Int)
        case region(frame: CGRect)
    }

    package struct LongestSide: Decodable, Sendable {
        package let rawValue: Int

        package init(from decoder: any Decoder) throws { rawValue = try decoder.decode(within: 1...Int.max) }

        func fit(_ image: CGImage) throws(DomainError<AutomationReason>) -> CGImage {
            try DomainError<AutomationReason>.catching { try image.scaled(longestSide: rawValue, using: CapturePlan.imagingQueue?.ciContext) }
        }
    }

    package struct Annotation: Decodable, Sendable {
        let frame: CGRect
        let label: String
    }

    package struct Milliseconds: Decodable, Sendable {
        let duration: Duration

        package init(from decoder: any Decoder) throws { duration = .milliseconds(try decoder.decode(within: Double.leastNonzeroMagnitude...(Duration.seconds(Int64.max) / .milliseconds(1)))) }
    }

    @TaggedDecodable package enum Mode: Sendable {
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

    package static func scale(_ data: Data, longestSide: LongestSide) throws(DomainError<AutomationReason>) -> CGImage {
        switch CGImageSourceCreateWithData(data as CFData, nil).flatMap({ source in CGImageSourceCreateImageAtIndex(source, 0, nil) }) {
        case let image?: try longestSide.fit(image)
        case nil: throw .init(subject: "image data (\(data.count) bytes)", reason: .absent)
        }
    }

    package static func png(of image: CGImage) throws(DomainError<AutomationReason>) -> Data { try DomainError<AutomationReason>.catching { try image.encodedData() } }

    // --- [SCREEN]

    package static func screen(longestSide: LongestSide?) async throws(DomainError<AutomationReason>) -> [Result<Self, DomainError<AutomationReason>>] {
        try await granted("screenshot") { () async throws(DomainError<AutomationReason>) in
            try await CapturePlan.displays(connection: DomainError<AutomationReason>.catching { try ServerConnection() }).concurrentMap { plan in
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

    package func capture(
        _ source: Capture.Source, longestSide: Capture.LongestSide? = nil, annotations: [Capture.Annotation] = [], recognizeText: Bool = false
    ) async throws(DomainError<AutomationReason>) -> (frames: [Result<Capture, DomainError<AutomationReason>>], activation: ActivationState?, restored: DomainError<AutomationReason>?) {
        try await Capture.granted("capture of \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
            let reading: Locale.Language? = recognizeText ? language : nil
            let menus: Bool = hasOpenMenus()
            let (shots, activation, restored) = try await presenting(source[case: \.element].map { ref in [ref] } ?? []) { _ async throws(DomainError<AutomationReason>) in
                try await capturePlan(source, showing: menus).concurrentMap { entry in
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
                        case (.some, let side?): try side.fit(raw)
                        case (nil, _), (_, nil): raw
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

    func recognizeText(in windows: [CGWindowID], labels: [String]) async throws(DomainError<AutomationReason>) -> [CGWindowID: [RecognizedText]] {
        let (language, requested) = (self.language, Set(labels))
        let reads: [Result<[RecognizedText], DomainError<AutomationReason>>] =
            try await windows.isEmpty
            ? []
            : Capture.granted("recognize text in \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
                try await capturePlan(.windows(numbers: windows), showing: false).concurrentMap { entry in
                    await Result { () async throws(DomainError<AutomationReason>) -> [RecognizedText] in
                        let plan = try entry.get()
                        return try await Recognition.recognize(in: plan.capture(longestSide: nil), frame: plan.frame, language: language, purpose: .labels(requested)).text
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

extension Decoder {
    func decode<Value: Decodable & Comparable>(within bounds: ClosedRange<Value>) throws -> Value {
        let value = try Value(from: self)
        return switch value {
        case bounds: value
        default: throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "\(value) lies outside \(bounds)"))
        }
    }
}

extension Collection { fileprivate var nonEmpty: Self? { isEmpty ? nil : self } }
