private import Algorithms
internal import AppKit
internal import Foundation
private import OrderedCollections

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
        let found = kind.flatMap { kind in controller?.landmarks(kind) }.map { landmarks in Array(landmarks) }?.next(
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

extension [EditorLandmark] {
    func next(after location: Int?, length: Int? = nil, label: String? = nil, forward: Bool, naming filter: String, text: (Element) -> String) -> Element? {
        let stops = OrderedSet(self)
        let offset = location ?? NSNotFound
        let current = length.flatMap { stops.firstIndex(of: Element(range: NSRange(location: offset, length: $0), label: label)) }
        func matches(_ stop: Element) -> Bool { filter.isEmpty || text(stop).localizedStandardContains(filter) }
        let place = stops.partitioningIndex { stop in forward ? offset == NSNotFound || stop.range.location > offset : stop.range.location >= offset }
        let boundary = current.map { index in forward ? index + 1 : index } ?? place
        return forward ? stops[boundary...].first(where: matches) : stops[..<boundary].last(where: matches)
    }
}
