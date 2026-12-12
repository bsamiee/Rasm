public import CasePaths
public import Foundation
internal import Search

// --- [TYPES] ---------------------------------------------------------------------------

public enum FilterConjunction: String, CaseIterable, Codable, Hashable, Sendable {
    case all
    case any

    public var label: LocalizedStringResource {
        switch self {
        case .all: LocalizedStringResource("Match All", bundle: .module)
        case .any: LocalizedStringResource("Match Any", bundle: .module)
        }
    }
}

public enum TextFilterOperator: String, CaseIterable, Codable, Hashable, Sendable {
    case contains
    case doesNotContain
    case equals
    case startsWith
    case endsWith
    case isEmpty

    public var label: LocalizedStringResource {
        switch self {
        case .contains: LocalizedStringResource("contains", bundle: .module)
        case .doesNotContain: LocalizedStringResource("does not contain", bundle: .module)
        case .equals: LocalizedStringResource("is", bundle: .module)
        case .startsWith: LocalizedStringResource("starts with", bundle: .module)
        case .endsWith: LocalizedStringResource("ends with", bundle: .module)
        case .isEmpty: LocalizedStringResource("is empty", bundle: .module)
        }
    }
}

public enum NumericFilterOperator: String, CaseIterable, Codable, Hashable, Sendable {
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual

    public var label: LocalizedStringResource {
        switch self {
        case .equal: LocalizedStringResource("is", bundle: .module)
        case .notEqual: LocalizedStringResource("is not", bundle: .module)
        case .lessThan: LocalizedStringResource("is less than", bundle: .module)
        case .lessThanOrEqual: LocalizedStringResource("is at most", bundle: .module)
        case .greaterThan: LocalizedStringResource("is greater than", bundle: .module)
        case .greaterThanOrEqual: LocalizedStringResource("is at least", bundle: .module)
        }
    }
}

public enum DateFilterOperator: String, CaseIterable, Codable, Hashable, Sendable {
    case onDay
    case before
    case after

    public var label: LocalizedStringResource {
        switch self {
        case .onDay: LocalizedStringResource("is on", bundle: .module)
        case .before: LocalizedStringResource("is before", bundle: .module)
        case .after: LocalizedStringResource("is after", bundle: .module)
        }
    }
}

public enum ChoiceFilterOperator: String, CaseIterable, Codable, Hashable, Sendable {
    case isAnyOf
    case isNoneOf

    public var label: LocalizedStringResource {
        switch self {
        case .isAnyOf: LocalizedStringResource("is", bundle: .module)
        case .isNoneOf: LocalizedStringResource("is not", bundle: .module)
        }
    }
}

@CasePathable public enum FilterCondition: Codable, Equatable, Hashable, Sendable {
    case text(TextFilterOperator, String)
    case number(NumericFilterOperator, Double)
    case numberRange(ClosedRange<Double>)
    case date(DateFilterOperator, Date)
    case dateRange(ClosedRange<Date>)
    case choice(ChoiceFilterOperator, Set<String>)
    case flag(Bool)

    public var operatorLabel: LocalizedStringResource {
        switch self {
        case .text(let op, _): op.label
        case .number(let op, _): op.label
        case .numberRange: LocalizedStringResource("is between", bundle: .module)
        case .date(let op, _): op.label
        case .dateRange: LocalizedStringResource("is between", bundle: .module)
        case .choice(let op, _): op.label
        case .flag: LocalizedStringResource("is", bundle: .module)
        }
    }

    func valueSummary(choiceTitles: [String: String], locale: Locale, calendar: Calendar) -> String {
        let number = FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(0...2))
        let dateStyle = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let list = ListFormatStyle<StringStyle, [String]>.list(type: .and).locale(locale)
        return switch self {
        case .text(.isEmpty, _): ""
        case .text(_, let needle): needle
        case .number(_, let value): value.formatted(number)
        case .numberRange(let range): [range.lowerBound, range.upperBound].map(number.format).formatted(list)
        case .date(_, let date): date.formatted(dateStyle)
        case .dateRange(let range):
            Date.IntervalFormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone).format(range.lowerBound..<range.upperBound)
        case .choice(_, let selected): selected.sorted().map { id in choiceTitles[id] ?? id }.formatted(list)
        case .flag(let expected): String(localized: expected ? "True" : "False", bundle: .module, locale: locale)
        }
    }
}

@CasePathable public enum FilterValue: Equatable, Hashable, Sendable {
    case text(String)
    case number(Double)
    case date(Date)
    case choice(String)
    case choices(Set<String>)
    case flag(Bool)
}

@CasePathable public enum FilterFieldKind: Equatable, Sendable {
    case text
    case number(ClosedRange<Double>? = nil)
    case date(ClosedRange<Date>? = nil)
    case choice([OptionItem<String>])
    case flag

    func defaultCondition(referenceDate: Date) -> FilterCondition {
        switch self {
        case .text: .text(.contains, "")
        case .number(let bounds): .number(.equal, bounds?.lowerBound ?? 0)
        case .date(let bounds): .date(.onDay, bounds?.lowerBound ?? referenceDate)
        case .choice(let options): .choice(.isAnyOf, options.first { option in !option.isDisabled }.map { option in [option.id] } ?? [])
        case .flag: .flag(true)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FilterFieldDescriptor<FieldID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: FieldID
    public let title: LocalizedStringResource
    public let systemImage: String?
    public let kind: FilterFieldKind

    public init(id: FieldID, title: LocalizedStringResource, kind: FilterFieldKind, systemImage: String? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.systemImage = systemImage
    }
}

public struct FilterCriterion<FieldID: Hashable & Sendable>: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var fieldID: FieldID
    public var condition: FilterCondition
    public var isEnabled: Bool

    public init(fieldID: FieldID, condition: FilterCondition, isEnabled: Bool = true, id: UUID = UUID()) {
        self.id = id
        self.fieldID = fieldID
        self.condition = condition
        self.isEnabled = isEnabled
    }
}

extension FilterCriterion: Codable where FieldID: Codable {}

public struct FilterQuery<FieldID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    public var searchText: String
    public var conjunction: FilterConjunction
    public var criteria: [FilterCriterion<FieldID>]

    public init(searchText: String = "", conjunction: FilterConjunction = .all, criteria: [FilterCriterion<FieldID>] = []) {
        self.searchText = searchText
        self.conjunction = conjunction
        self.criteria = criteria
    }

    public var isEmpty: Bool { searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && criteria.isEmpty }

    public var activeCriteria: [FilterCriterion<FieldID>] { criteria.filter(\.isEnabled) }

    public mutating func add(_ criterion: FilterCriterion<FieldID>) { criteria.append(criterion) }

    public mutating func remove(id: FilterCriterion<FieldID>.ID) { criteria.removeAll { criterion in criterion.id == id } }

    public mutating func clear() {
        searchText = ""
        criteria.removeAll()
    }
}

extension FilterQuery: Codable where FieldID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilterCondition {
    public func matches(_ value: FilterValue, calendar: Calendar = .current, locale: Locale = .current) -> Bool {
        switch (value, self) {
        case (.text(let candidate), .text(let op, let needle)): return matchesText(candidate, operator: op, needle: needle, locale: locale)

        case (.number(let candidate), .number(let op, let target)):
            return switch op {
            case .equal: candidate == target
            case .notEqual: candidate != target
            case .lessThan: candidate < target
            case .lessThanOrEqual: candidate <= target
            case .greaterThan: candidate > target
            case .greaterThanOrEqual: candidate >= target
            }

        case (.number(let candidate), .numberRange(let range)): return range.contains(candidate)

        case (.date(let candidate), .date(let op, let target)):
            let day = calendar.startOfDay(for: candidate)
            let targetDay = calendar.startOfDay(for: target)
            return switch op {
            case .onDay: day == targetDay
            case .before: day < targetDay
            case .after: day > targetDay
            }

        case (.date(let candidate), .dateRange(let range)):
            let day = calendar.startOfDay(for: candidate)
            let lower = calendar.startOfDay(for: range.lowerBound)
            let upper = calendar.startOfDay(for: range.upperBound)
            return day >= lower && day <= upper

        case (.choice(let candidate), .choice(let op, let allowed)):
            return switch op {
            case .isAnyOf: allowed.contains(candidate)
            case .isNoneOf: !allowed.contains(candidate)
            }

        case (.choices(let candidates), .choice(let op, let allowed)):
            return switch op {
            case .isAnyOf: !candidates.isDisjoint(with: allowed)
            case .isNoneOf: candidates.isDisjoint(with: allowed)
            }

        case (.flag(let candidate), .flag(let expected)): return candidate == expected

        default: return false
        }
    }

    private func matchesText(_ candidate: String, operator op: TextFilterOperator, needle: String, locale: Locale) -> Bool {
        let foldOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return switch op {
        case .isEmpty: candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .contains: needle.isEmpty || candidate.range(of: needle, options: foldOptions, locale: locale) != nil
        case .doesNotContain: needle.isEmpty || candidate.range(of: needle, options: foldOptions, locale: locale) == nil
        case .equals: candidate.compare(needle, options: foldOptions, locale: locale) == .orderedSame
        case .startsWith: needle.isEmpty || candidate.range(of: needle, options: foldOptions.union(.anchored), locale: locale) != nil
        case .endsWith: needle.isEmpty || candidate.range(of: needle, options: foldOptions.union([.anchored, .backwards]), locale: locale) != nil
        }
    }
}

extension FilterQuery {
    public func matches<Record>(
        _ record: Record, value: (Record, FieldID) -> FilterValue?, searchableText: (Record) -> String = { _ in "" }, calendar: Calendar = .current, locale: Locale = .current
    ) -> Bool {
        let matcher = SearchMatcher(searchText, locale: locale)
        let active = criteria.lazy.filter(\.isEnabled)
        func matchesCriterion(_ criterion: FilterCriterion<FieldID>) -> Bool { value(record, criterion.fieldID).map { criterion.condition.matches($0, calendar: calendar, locale: locale) } ?? false }
        let matchesSearch = matcher.isEmpty || matcher.score(title: searchableText(record)) != nil
        return matchesSearch && (conjunction == .all ? active.allSatisfy(matchesCriterion) : active.isEmpty || active.contains(where: matchesCriterion))
    }
}
