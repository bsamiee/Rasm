private import Algorithms
internal import AppKit
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorRotors: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
    weak var controller: EditorTextController?
    private lazy var rotors = EditorLandmark.Kind.allCases.map { kind in (kind: kind, rotor: NSAccessibilityCustomRotor(rotorType: kind == .headings ? .heading : .custom, itemSearchDelegate: self)) }

    func offered(in locale: Locale) -> [NSAccessibilityCustomRotor] {
        rotors.filter { kind, _ in controller?.landmarks(kind).isEmpty == false }.map { kind, rotor in
            rotor.label = kind.label.resolved(in: locale)
            return rotor
        }
    }

    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor parameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        let kind = rotors.first { entry in entry.rotor === rotor }?.kind
        let (textView, current) = (controller?.textView, parameters.currentItem)
        let found = kind.flatMap { kind in controller?.landmarks(kind) }?.next(
            after: current?.targetRange.location, length: current?.targetRange.length, label: current?.customLabel, forward: parameters.searchDirection == .next, naming: parameters.filterString
        ) { landmark in landmark.label ?? textView?.accessibilityString(for: landmark.range) ?? "" }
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

struct EditorLandmark: Hashable, Sendable {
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
            case .matches: LocalizedStringResource.matches
            case .problems: LocalizedStringResource.problems
            case .breakpoints: LocalizedStringResource.breakpoints
            case .changes: LocalizedStringResource.changes
            case .marks: LocalizedStringResource.marks
            case .folds: LocalizedStringResource.folds
            case .headings: LocalizedStringResource.headings
            }
        }
    }

    let range: NSRange
    var label: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BidirectionalCollection where Element == EditorLandmark {
    func next(after location: Int?, length: Int? = nil, label: String? = nil, forward: Bool, naming filter: String, text: (Element) -> String) -> Element? {
        let offset = location ?? NSNotFound
        let current = length.map { length in EditorLandmark(range: NSRange(location: offset, length: length), label: label) }
        func search(_ stops: some Sequence<EditorLandmark>) -> EditorLandmark? {
            stops.lazy.uniqued().drop { stop in offset != NSNotFound && stop != current && (forward ? stop.range.location <= offset : stop.range.location >= offset) }.first { stop in
                stop != current && (filter.isEmpty || text(stop).localizedStandardContains(filter))
            }
        }
        return forward ? search(self) : search(reversed())

    }
}
