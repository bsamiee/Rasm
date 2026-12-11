internal import Applications
internal import CasePathsCore
package import CoreGraphics
internal import Encoding
package import Errors
package import Foundation
internal import Imaging
internal import ImageIO
internal import Privacy
internal import Processes
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package struct Capture: Encodable, Sendable {
    // --- [TYPES]

    @TaggedDecodable
    package enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: Int)
        case region(frame: CGRect)

        var ref: Int? {
            if case .element(let ref) = self { ref } else { nil }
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

    package enum Mode: Decodable, Sendable {
        @TaggedDecodable
        fileprivate enum Decoded {
            case still(annotations: [Capture.Annotation], text: Bool?)
            case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Double, movie: URL?)
        }

        case still(annotations: [Annotation], text: Bool)
        case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Duration, movie: URL?)

        package init(from decoder: any Decoder) throws {
            self =
                switch try Decoded(from: decoder) {
                    case .still(let annotations, let text):
                        .still(annotations: annotations, text: text ?? false)
                    case .recording(let keyFrameLimit, let duration, let movie):
                        .recording(keyFrameLimit: keyFrameLimit, duration: .milliseconds(duration), movie: movie)
                }
        }
    }

    private enum CodingKeys: CodingKey {
        case png, width, height, frame, windows, backingStore, document, activation, text, barcodes, tables
    }

    // --- [STATE]

    let image: CGImage
    let frame: CGRect
    let windows: [CGWindowID]
    let backingStore: Bool
    let document: URL?
    var activation: ApplicationSession.ActivationState?
    let recognized: Recognition?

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
        if let lines = recognized?.text, !lines.isEmpty { try fields.encode(lines, forKey: .text) }
        if let codes = recognized?.barcodes, !codes.isEmpty { try fields.encode(codes, forKey: .barcodes) }
        if let tables = recognized?.tables, !tables.isEmpty { try fields.encode(tables, forKey: .tables) }
    }

    // --- [IMAGES]

    package static func scale(_ data: Data, longestSide: LongestSide) throws(DomainError<AutomationReason>) -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw DomainError<AutomationReason>(subject: "image data (\(data.count) bytes)", reason: .absent)
        }
        return try DomainError<AutomationReason>.mapping(imaging: image.scaled(longestSide: longestSide.rawValue, using: CapturePlan.imagingQueue?.ciContext))
    }

    package static func png(of image: CGImage) throws(DomainError<AutomationReason>) -> Data {
        try DomainError<AutomationReason>.mapping(imaging: image.encodedData())
    }

    // --- [SCREEN]

    package static func screen(longestSide: LongestSide?) async throws(DomainError<AutomationReason>) -> [Result<Self, DomainError<AutomationReason>>] {
        if let missing = Permission.screenCapture.missing {
            throw DomainError<AutomationReason>(subject: "screenshot", reason: .privacy(missing))
        }
        let connection = try DomainError<AutomationReason>.mapping(ServerConnection())
        let plans: [CapturePlan] = try await CapturePlan.displays(connection: connection)
        return await concurrentMap(plans) { plan in
            await Result { () async throws(DomainError<AutomationReason>) -> Self in
                Self(
                    image: try await plan.capture(longestSide: longestSide),
                    frame: plan.frame,
                    windows: plan.windows,
                    backingStore: false,
                    document: nil,
                    recognized: nil,
                )
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func still(_ ref: Int) async throws(DomainError<AutomationReason>) -> CGImage {
        let plans = try await capturePlan(.element(ref: ref), showing: hasOpenMenus()).plans
        guard let plan = plans.first else {
            throw DomainError<AutomationReason>(subject: "element ref \(ref)", reason: .absent)
        }
        return try await plan.get().capture(longestSide: nil)
    }

    package func capture(
        _ source: Capture.Source,
        longestSide: Capture.LongestSide? = nil,
        annotations: [Capture.Annotation] = [],
        recognizeText: Bool = false,
    ) async throws(DomainError<AutomationReason>) -> (
        frames: [Result<Capture, DomainError<AutomationReason>>], activation: ApplicationSession.ActivationState?, restored: DomainError<AutomationReason>?
    ) {
        if let missing = Permission.screenCapture.missing {
            throw DomainError<AutomationReason>(subject: "capture of \(instance.displayName)", reason: .privacy(missing))
        }
        let menus: Bool = hasOpenMenus()
        let targetLanguage: Locale.Language? = recognizeText ? language : nil
        let captureSide: Capture.LongestSide? = recognizeText ? nil : longestSide
        let (rawCaptures, activation, restored) = try await presenting(source.ref) {
            () async throws(DomainError<AutomationReason>) -> [Result<(image: CGImage, plan: CapturePlan), DomainError<AutomationReason>>] in
            let plans = try await capturePlan(source, showing: menus).plans
            return await concurrentMap(plans) { entry in
                await Result { () async throws(DomainError<AutomationReason>) -> (image: CGImage, plan: CapturePlan) in
                    let plan = try entry.get()
                    return (try await plan.capture(longestSide: captureSide), plan)
                }
            }
        }
        let shown: [CGWindowID: URL] = documents()
        let frames: [Result<Capture, DomainError<AutomationReason>>] = await concurrentMap(rawCaptures) { entry in
            await Result { () async throws(DomainError<AutomationReason>) -> Capture in
                let (raw, planned) = try entry.get()
                let sized: CGImage =
                    if recognizeText, let longestSide {
                        try DomainError<AutomationReason>.mapping(imaging: raw.scaled(longestSide: longestSide.rawValue, using: CapturePlan.imagingQueue?.ciContext))
                    } else { raw }
                let recognized: Recognition? =
                    if let targetLanguage {
                        try await Recognition.recognize(
                            in: raw,
                            frame: planned.frame,
                            language: targetLanguage,
                            purpose: .capture(delivered: CGSize(width: sized.width, height: sized.height)),
                        )
                    } else {
                        nil
                    }
                let marked: CGImage = try sized.draw(annotations, in: planned.frame)
                let document: URL? = planned.windows.lazy.compactMap { number in shown[number] }.first
                return Capture(
                    image: marked,
                    frame: planned.frame,
                    windows: planned.windows,
                    backingStore: planned.backingStore,
                    document: document,
                    activation: activation,
                    recognized: recognized,
                )
            }
        }
        return (frames, activation, restored)
    }

    func recognizeText(in windows: [CGWindowID], labels: [String]) async throws(DomainError<AutomationReason>) -> [CGWindowID: [RecognizedText]] {
        guard !windows.isEmpty else { return [:] }
        if let missing = Permission.screenCapture.missing {
            throw DomainError<AutomationReason>(subject: "recognize text in \(instance.displayName)", reason: .privacy(missing))
        }
        let plans = try await capturePlan(.windows(numbers: windows), showing: false).plans
        let targetLanguage = language
        let requested = Set(labels)
        let recognized: [(CGWindowID, [RecognizedText]?)] = try await concurrentMap(Array(zip(windows, plans))) { window, entry async throws(DomainError<AutomationReason>) in
            do throws(DomainError<AutomationReason>) {
                let plan = try entry.get()
                let image = try await plan.capture(longestSide: nil)
                let lines = try await Recognition.recognize(
                    in: image,
                    frame: plan.frame,
                    language: targetLanguage,
                    purpose: .labels(requested),
                ).text
                return (window, lines)
            } catch  where error.reason.is(\.absent) || error.reason.is(\.noBackingStore) {
                return (window, nil)
            }
        }
        return Dictionary(
            recognized.compactMap { window, lines in
                lines.map { text in (window, text) }
            },
            uniquingKeysWith: { first, _ in first },
        )
    }
}

private func concurrentMap<Input: Sendable, Output: Sendable, Failure: Error>(
    _ items: [Input],
    transform: @escaping @Sendable (Input) async throws(Failure) -> Output,
) async throws(Failure) -> [Output] {
    guard !items.isEmpty else { return [] }
    if items.count == 1, let only = items.first {
        return [try await transform(only)]
    }
    return try await withTaskGroup(of: (Int, Result<Output, Failure>).self) { group -> Result<[Output], Failure> in
        for (index, item) in items.enumerated() {
            group.addTask {
                (index, await Result { () async throws(Failure) in try await transform(item) })
            }
        }
        var ordered = [Output?](repeating: nil, count: items.count)
        for await (index, outcome) in group {
            switch outcome {
                case .success(let output):
                    ordered[index] = output
                case .failure(let error):
                    group.cancelAll()
                    return .failure(error)
            }
        }
        return .success(ordered.compactMap(\.self))
    }.get()
}
