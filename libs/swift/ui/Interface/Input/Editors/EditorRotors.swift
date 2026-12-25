internal import AppKit
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct EditorLandmark: Equatable, Sendable {
    enum Kind: CaseIterable, Sendable {
        case matches
        case problems
        case breakpoints
        case changes
        case marks
        case folds
        case headings

        var label: LocalizedStringResource {
            switch self {
            case .matches: LocalizedStringResource("Matches", bundle: .module)
            case .problems: LocalizedStringResource("Problems", bundle: .module)
            case .breakpoints: LocalizedStringResource("Breakpoints", bundle: .module)
            case .changes: LocalizedStringResource("Changes", bundle: .module)
            case .marks: LocalizedStringResource("Marks", bundle: .module)
            case .folds: LocalizedStringResource("Folds", bundle: .module)
            case .headings: LocalizedStringResource("Headings", bundle: .module)
            }
        }
    }

    let range: NSRange
    var label: String?
}

@MainActor final class EditorRotors: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
    weak var textView: NSTextView?
    var landmarks: (@MainActor (EditorLandmark.Kind) -> [EditorLandmark])?
    private var rotors: [(kind: EditorLandmark.Kind, rotor: NSAccessibilityCustomRotor)] = []

    func offered(in locale: Locale) -> [NSAccessibilityCustomRotor] {
        rotors = EditorLandmark.Kind.allCases.filter { kind in landmarks?(kind).isEmpty == false }.map { kind in
            (
                kind,
                kind == .headings
                    ? NSAccessibilityCustomRotor(rotorType: .heading, itemSearchDelegate: self) : NSAccessibilityCustomRotor(label: kind.label.resolved(in: locale), itemSearchDelegate: self)
            )
        }
        return rotors.map(\.rotor)
    }

    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor parameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        let kind = rotors.first { entry in entry.rotor === rotor }?.kind
        let current = parameters.currentItem.map(\.targetRange.location)
        let found = kind.flatMap { kind in landmarks?(kind) }?.next(after: current == NSNotFound ? nil : current, forward: parameters.searchDirection == .next, naming: parameters.filterString) {
            landmark in landmark.label ?? textView.map { view in (view.string as NSString).substring(with: landmark.range) } ?? ""
        }
        return found.flatMap { landmark in
            textView.map { view in
                let result = NSAccessibilityCustomRotor.ItemResult(targetElement: view)
                result.targetRange = landmark.range
                result.customLabel = landmark.label
                return result
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [EditorLandmark] {
    func next(after location: Int?, forward: Bool, naming filter: String, text: (Element) -> String) -> Element? {
        let named = filter.isEmpty ? self : self.filter { landmark in text(landmark).localizedStandardContains(filter) }
        return forward
            ? named.first { landmark in location.map { location in landmark.range.location > location } ?? true }
            : named.last { landmark in location.map { location in landmark.range.location < location } ?? true }
    }
}
