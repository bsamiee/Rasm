internal import AppKit
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import FoundationModels
internal import MemberwiseInit
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct GeneratedLabel: Encodable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct Policy: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case margin
            case maxConcurrent
            case instructions
        }

        public static let standard = Self()

        public var margin: CGFloat = 4
        public var maxConcurrent: Int = 1
        public var instructions: String? = nil

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            margin = try fields.decode(forKey: .margin, default: margin)
            try DecodingError.require(margin.isFinite && margin >= 0, .dataCorruptedError(forKey: .margin, in: fields, debugDescription: "Expected a nonnegative margin"))
            maxConcurrent = try fields.decodeIfPresent(PositiveInteger.self, forKey: .maxConcurrent)?.rawValue ?? maxConcurrent
            instructions = try fields.decodeIfPresent(String.self, forKey: .instructions)
        }
    }

    public let ref: Int
    public let frame: CGRect
    public let name: String

    static func crop(_ control: CGRect, from image: CGImage, showing shown: CGRect, margin: CGFloat = Policy.standard.margin) -> CGImage? {
        image.captureCrop(control.insetBy(dx: -margin, dy: -margin), in: shown)?.image
    }

    static func labels(
        for controls: [(ref: Int, frame: CGRect)], in image: CGImage, showing shown: CGRect, language: Locale.Language, policy: Policy, session: ApplicationSession
    ) async throws(AutomationError) -> [Self] {
        let instructions =
            policy.instructions ?? """
                The image shows one control of an app's interface. Say what the control does, in at most four words of the language \(language.minimalIdentifier). \
                Answer with these words alone.
                """
        return try await controls.concurrentMap(maxConcurrent: max(1, policy.maxConcurrent)) { control throws(AutomationError) -> Self? in
            try await session.requireOpen()
            return switch crop(control.frame, from: image, showing: shown, margin: policy.margin) {
            case let picture?: try await name(of: picture, instructions: instructions).map { name in Self(ref: control.ref, frame: control.frame, name: name) }
            case nil: nil
            }
        }.compactMap(\.self)
    }

    private static func name(of image: CGImage, instructions: String) async throws(AutomationError) -> String? {
        let session = LanguageModelSession(instructions: instructions)
        do {
            let text = try await session.respond(options: GenerationOptions(samplingMode: .greedy)) { Attachment(image) }.content
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return name.isEmpty ? nil : name
        } catch LanguageModelError.guardrailViolation, LanguageModelError.refusal { return nil } catch { throw AutomationError(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Control {
    var isUnlabeled: Bool {
        let shows =
            switch kind {
            case .action, .toggle, .choice, .item: true
            case .collection, .row, .number, .measure, .text, .color, .date, .region, .label: role == .image
            }
        return shows && presentation.label == nil && presentation.labels == nil && presentation.help == nil
    }
}

extension ApplicationSession {
    func unlabeledControls(in windows: [CGWindowID]) -> [(ref: Int, frame: CGRect)] {
        let selected = Set(windows)
        return open.values.lazy.filter { container in container.window.map(selected.contains) == true }.flatMap(\.controls).filter(\.isUnlabeled).compactMap { control in
            control.frame.map { frame in (control.ref, frame) }
        }
    }
}
