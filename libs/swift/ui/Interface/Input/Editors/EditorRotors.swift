private import Algorithms
internal import AppKit
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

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

@MainActor final class EditorRotors: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
    weak var textView: NSTextView?
    var landmarks: (@MainActor (EditorLandmark.Kind) -> [EditorLandmark])?
    private lazy var rotors = EditorLandmark.Kind.allCases.map { kind in (kind: kind, rotor: NSAccessibilityCustomRotor(rotorType: kind == .headings ? .heading : .custom, itemSearchDelegate: self)) }

    func offered(in locale: Locale) -> [NSAccessibilityCustomRotor] {
        rotors.filter { landmarks?($0.kind).isEmpty == false }.map { kind, rotor in
            rotor.label = kind.label.resolved(in: locale)
            return rotor
        }
    }

    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor parameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        let kind = rotors.first { entry in entry.rotor === rotor }?.kind
        let current = parameters.currentItem
        let found = kind.flatMap { kind in landmarks?(kind) }?.next(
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [EditorLandmark] {
    func next(after location: Int?, length: Int? = nil, label: String? = nil, forward: Bool, naming filter: String, text: (Element) -> String) -> Element? {
        let stops = uniqued()
        let eligible: ArraySlice<Element>
        switch location {
        case let offset? where offset != NSNotFound:
            let start = stops.partitioningIndex { $0.range.location >= offset }
            let end = stops[start...].partitioningIndex { $0.range.location > offset }
            let current = stops[start..<end].firstIndex { $0.range.length == length && $0.label == label }
            eligible = switch forward {
            case true: stops[(current.map(stops.index(after:)) ?? end)...]
            case false: stops[..<(current ?? start)]
            }
        case .some, nil: eligible = stops[...]
        }
        func matches(_ stop: Element) -> Bool { filter.isEmpty || text(stop).localizedStandardContains(filter) }
        return switch forward {
        case true: eligible.first(where: matches)
        case false: eligible.last(where: matches)
        }
    }
}
