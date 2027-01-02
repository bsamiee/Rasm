private import Algorithms
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension EditorBehavior {
    public enum Rotor: CaseIterable, Hashable, Sendable {
        case matches
        case problems
        case breakpoints
        case changes
        case marks
        case folds
        case headings

        var traits: (label: LocalizedStringResource, isHeading: Bool) {
            switch self {
            case .matches: (.matches, false)
            case .problems: (.problems, false)
            case .breakpoints: (.breakpoints, false)
            case .changes: (.changes, false)
            case .marks: (.marks, false)
            case .folds: (.folds, false)
            case .headings: (.headings, true)
            }
        }
    }
}

struct EditorLandmark: Hashable, Sendable {
    let range: NSRange
    var label: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BidirectionalCollection where Element == EditorLandmark {
    func next(after location: Int?, length: Int? = nil, label: String? = nil, forward: Bool, naming filter: String, text: (Element) -> String) -> Element? {
        let offset = location ?? NSNotFound
        let current = length.map { length in EditorLandmark(range: NSRange(location: offset, length: length), label: label) }
        let groups = lazy.chunked(on: \.range.location)
        func match(_ group: (Int, SubSequence)) -> Element? {
            let (place, entries) = group
            let stops = entries.uniqued(on: \.self)
            func matches(_ stop: Element) -> Bool { filter.isEmpty || text(stop).localizedStandardContains(filter) }
            let index = current.flatMap(stops.firstIndex(of:))
            return forward
                ? stops[(place == offset ? index.map { $0 + 1 } ?? stops.endIndex : stops.startIndex)...].first(where: matches)
                : stops[..<(place == offset ? index ?? stops.startIndex : stops.endIndex)].last(where: matches)
        }
        return forward
            ? groups.drop { place, _ in offset != NSNotFound && place < offset }.firstNonNil(match)
            : groups.reversed().lazy.drop { place, _ in offset != NSNotFound && place > offset }.firstNonNil(match)
    }
}
