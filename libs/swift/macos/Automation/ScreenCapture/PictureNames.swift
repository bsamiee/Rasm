internal import AppKit
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import FoundationModels
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct PictureName: Encodable, Equatable, Sendable {
    static let margin: CGFloat = 4

    public let ref: Int
    public let frame: CGRect
    public let name: String

    static func cut(_ picture: CGRect, from image: CGImage, showing shown: CGRect) -> CGImage? {
        let scale = CGSize(width: CGFloat(image.width) / shown.width, height: CGFloat(image.height) / shown.height)
        let framed = picture.insetBy(dx: -margin, dy: -margin).intersection(shown)
        let pixels = framed.offsetBy(dx: -shown.minX, dy: -shown.minY).applying(CGAffineTransform(scaleX: scale.width, y: scale.height)).integral
        return framed.isEmpty ? nil : image.cropping(to: pixels)
    }

    static func names(of pictures: [(ref: Int, frame: CGRect)], in image: CGImage, showing shown: CGRect, language: Locale.Language) async throws(AutomationError) -> [Self] {
        try await pictures.concurrentMap(maxConcurrent: 1) { picture throws(AutomationError) -> Self? in
            switch cut(picture.frame, from: image, showing: shown) {
            case let cutout?: try await name(of: cutout, language: language).map { name in Self(ref: picture.ref, frame: picture.frame, name: name) }
            case nil: nil
            }
        }.compactMap(\.self)
    }

    private static func name(of picture: CGImage, language: Locale.Language) async throws(AutomationError) -> String? {
        let session = LanguageModelSession(
            instructions: """
                The picture shows one control of an app's interface. Say what the control does, in at most four words of the language \(language.minimalIdentifier). \
                Answer with these words alone.
                """)
        let answer = await Result { () async throws(any Error) in try await session.respond(options: GenerationOptions(samplingMode: .greedy)) { Attachment(picture) }.content }
        switch answer {
        case .success(let text):
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return name.isEmpty ? nil : name
        case .failure(let error as LanguageModelError) where error.declinesPicture: return nil
        case .failure(let error): throw AutomationError(error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LanguageModelError {
    fileprivate var declinesPicture: Bool {
        switch self {
        case .guardrailViolation, .refusal: true
        default: false
        }
    }
}

extension Control {
    var isNameless: Bool {
        let shows =
            switch kind {
            case .action, .toggle, .choice, .item: true
            case .collection, .row, .number, .measure, .text, .color, .date, .region, .label: role == .image
            }
        return shows && self.label == nil && self.labels == nil && self.help == nil
    }
}

extension ApplicationSession {
    func namelessPictures(in windows: [CGWindowID]) -> [(ref: Int, frame: CGRect)] {
        open.values.filter { container in container.window.map(windows.contains) == true }.flatMap(\.controls).filter(\.isNameless).compactMap { control in
            control.frame.map { frame in (control.ref, frame) }
        }
    }
}
