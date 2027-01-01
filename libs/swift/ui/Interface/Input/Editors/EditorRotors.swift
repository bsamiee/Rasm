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
            let available: ArraySlice<Element> =
                switch place {
                case offset: current.flatMap(stops.firstIndex(of:)).map { index in forward ? stops[(index + 1)...] : stops[..<index] } ?? []
                default: stops[...]
                }
            func matches(_ stop: Element) -> Bool { filter.isEmpty || text(stop).localizedStandardContains(filter) }
            return forward ? available.first(where: matches) : available.last(where: matches)
        }
        return forward
            ? groups.drop { place, _ in offset != NSNotFound && place < offset }.firstNonNil(match)
            : groups.reversed().lazy.drop { place, _ in offset != NSNotFound && place > offset }.firstNonNil(match)
    }
}
