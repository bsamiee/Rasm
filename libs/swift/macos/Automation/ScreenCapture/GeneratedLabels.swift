internal import AppKit
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import FoundationModels
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct GeneratedLabel: Encodable, Equatable, Sendable {
    static let margin: CGFloat = 4

    public let ref: Int
    public let frame: CGRect
    public let name: String

    static func crop(_ control: CGRect, from image: CGImage, showing shown: CGRect) -> CGImage? { image.captureCrop(control.insetBy(dx: -margin, dy: -margin), in: shown)?.image }

    static func labels(for controls: [(ref: Int, frame: CGRect)], in image: CGImage, showing shown: CGRect, language: Locale.Language) async throws(AutomationError) -> [Self] {
        let crops = controls.compactMap { control in crop(control.frame, from: image, showing: shown).map { (control: control, image: $0) } }
        return try await crops.concurrentMap(maxConcurrent: 1) { crop throws(AutomationError) -> Self? in
            try await name(of: crop.image, language: language).map { name in Self(ref: crop.control.ref, frame: crop.control.frame, name: name) }
        }.compactMap(\.self)
    }

    private static func name(of image: CGImage, language: Locale.Language) async throws(AutomationError) -> String? {
        let session = LanguageModelSession(
            instructions: """
                The image shows one control of an app's interface. Say what the control does, in at most four words of the language \(language.minimalIdentifier). \
                Answer with these words alone.
                """)
        let answer = await Result { () async throws(any Error) in try await session.respond(options: GenerationOptions(samplingMode: .greedy)) { Attachment(image) }.content }
        switch answer {
        case .success(let text):
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return name.isEmpty ? nil : name
        case .failure(let error as LanguageModelError) where error.declinesImage: return nil
        case .failure(let error): throw AutomationError(error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LanguageModelError {
    fileprivate var declinesImage: Bool {
        switch self {
        case .guardrailViolation, .refusal: true
        default: false
        }
    }
}

extension Control {
    var isUnlabeled: Bool {
        let shows =
            switch kind {
            case .action, .toggle, .choice, .item: true
            case .collection, .row, .number, .measure, .text, .color, .date, .region, .label: role == .image
            }
        return shows && self.label == nil && self.labels == nil && self.help == nil
    }
}

extension ApplicationSession {
    func unlabeledControls(in windows: [CGWindowID]) -> [(ref: Int, frame: CGRect)] {
        open.values.filter { container in container.window.map(windows.contains) == true }.flatMap(\.controls).filter(\.isUnlabeled).compactMap { control in
            control.frame.map { frame in (control.ref, frame) }
        }
    }
}
