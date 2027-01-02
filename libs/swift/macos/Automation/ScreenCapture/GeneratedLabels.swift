internal import Algorithms
internal import AppKit
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
public import FoundationModels
internal import MemberwiseInit
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct GeneratedLabel: Encodable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct Policy: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case margin
            case maxConcurrent
            case maxWords
            case instructions
        }

        public static let standard = Self()

        public var margin: CGFloat = 4
        public var maxConcurrent: Int = 1
        public var maxWords: Int = 4
        public var instructions: String? = nil
        public var model: SystemLanguageModel = .default
        public var options: GenerationOptions = GenerationOptions(samplingMode: .greedy)

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            margin = try fields.decode(forKey: .margin, default: margin)
            try DecodingError.require(margin.isFinite && margin >= 0, .dataCorruptedError(forKey: .margin, in: fields, debugDescription: "Expected a nonnegative margin"))
            maxConcurrent = try fields.decodeIfPresent(PositiveInteger.self, forKey: .maxConcurrent)?.rawValue ?? maxConcurrent
            maxWords = try fields.decodeIfPresent(PositiveInteger.self, forKey: .maxWords)?.rawValue ?? maxWords
            instructions = try fields.decodeIfPresent(String.self, forKey: .instructions)
        }
    }

    public let ref: Int
    public let frame: CGRect
    public let name: String

    static func crop(_ control: CGRect, from image: CGImage, showing shown: CGRect, margin: CGFloat = Policy.standard.margin) -> CGImage? {
        control.intersection(shown).isFiniteNonEmpty ? image.captureCrop(control.insetBy(dx: -margin, dy: -margin), in: shown)?.image : nil
    }

    static func labels(
        for controls: [(ref: Int, frame: CGRect)], in image: CGImage, showing shown: CGRect, language: Locale.Language, policy: Policy, session: ApplicationSession
    ) async throws(AutomationError) -> [Self] {
        let pictures = OrderedDictionary(
            uniqueKeysWithValues: controls.lazy.map(\.frame).uniqued().compactMap { frame in crop(frame, from: image, showing: shown, margin: policy.margin).map { (frame, $0) } })
        try AutomationError.checkCancellation()
        let names = try await pictures.isEmpty ? [] : names(of: Array(pictures.values), language: language, policy: policy, session: session)
        return controls.compactMap { control in pictures.index(forKey: control.frame).flatMap { names[$0] }.map { Self(ref: control.ref, frame: control.frame, name: $0) } }
    }

    private static func names(of pictures: [CGImage], language: Locale.Language, policy: Policy, session: ApplicationSession) async throws(AutomationError) -> [String?] {
        let model = policy.model
        let unavailability: (any Error)? =
            switch model.availability {
            case .unavailable(let reason): SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: String(describing: reason)))
            case .available where !model.capabilities.contains(.vision):
                LanguageModelError.unsupportedCapability(.init(capability: .vision, debugDescription: "The on-device model cannot interpret images."))
            case .available: nil
            }
        try unavailability.map { failure in AutomationError(failure) }?.raise()
        let identifier = language.minimalIdentifier
        let locale = language.languageCode != nil && model.supportsLocale(Locale(identifier: identifier)) ? " Answer in \(identifier)." : ""
        let prompt = policy.instructions ?? "The image shows one control of an app's interface. Say what the control does in at most \(policy.maxWords) words.\(locale) Give only the label."
        return try await pictures.concurrentMap(maxConcurrent: max(1, policy.maxConcurrent)) { picture throws(AutomationError) -> String? in
            try await session.requireOpen()
            let request = LanguageModelSession(model: model, instructions: prompt)
            do {
                let text = try await request.respond(options: policy.options) { Attachment(picture) }.content
                return text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).nonEmpty
            } catch LanguageModelError.guardrailViolation, LanguageModelError.refusal { return nil } catch { throw AutomationError(error) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Control { var isUnlabeled: Bool { (kind.traits.acceptsGeneratedLabel || role == .image) && presentation.label == nil && presentation.labels == nil && presentation.help == nil } }

extension ApplicationSession {
    func unlabeledControls(in windows: [CGWindowID]) -> [(ref: Int, frame: CGRect)] {
        let selected = Set(windows)
        return open.values.lazy.filter { container in container.window.map(selected.contains) == true }.flatMap(\.controls).filter(\.isUnlabeled).compactMap { control in
            control.frame.map { frame in (control.ref, frame) }
        }
    }
}
