public import CasePaths
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum FilterConjunction: String, CaseIterable, Codable, Hashable, Sendable {
    case all
    case any

    public var label: LocalizedStringResource {
        switch self {
            case .all: LocalizedStringResource("Match All", bundle: #bundle)
            case .any: LocalizedStringResource("Match Any", bundle: #bundle)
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
            case .contains: LocalizedStringResource("contains", bundle: #bundle)
            case .doesNotContain: LocalizedStringResource("does not contain", bundle: #bundle)
            case .equals: LocalizedStringResource("is", bundle: #bundle)
            case .startsWith: LocalizedStringResource("starts with", bundle: #bundle)
            case .endsWith: LocalizedStringResource("ends with", bundle: #bundle)
            case .isEmpty: LocalizedStringResource("is empty", bundle: #bundle)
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
            case .equal: LocalizedStringResource("is", bundle: #bundle)
            case .notEqual: LocalizedStringResource("is not", bundle: #bundle)
            case .lessThan: LocalizedStringResource("is less than", bundle: #bundle)
            case .lessThanOrEqual: LocalizedStringResource("is at most", bundle: #bundle)
            case .greaterThan: LocalizedStringResource("is greater than", bundle: #bundle)
            case .greaterThanOrEqual: LocalizedStringResource("is at least", bundle: #bundle)
        }
    }
}

public enum DateFilterOperator: String, CaseIterable, Codable, Hashable, Sendable {
    case onDay
    case before
    case after

    public var label: LocalizedStringResource {
        switch self {
            case .onDay: LocalizedStringResource("is on", bundle: #bundle)
            case .before: LocalizedStringResource("is before", bundle: #bundle)
            case .after: LocalizedStringResource("is after", bundle: #bundle)
        }
    }
}

public enum ChoiceFilterOperator: String, CaseIterable, Codable, Hashable, Sendable {
    case isAnyOf
    case isNoneOf

    public var label: LocalizedStringResource {
        switch self {
            case .isAnyOf: LocalizedStringResource("is", bundle: #bundle)
            case .isNoneOf: LocalizedStringResource("is not", bundle: #bundle)
        }
    }
}

@CasePathable
public enum FilterCondition: Codable, Equatable, Hashable, Sendable {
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
            case .numberRange: LocalizedStringResource("is between", bundle: #bundle)
            case .date(let op, _): op.label
            case .dateRange: LocalizedStringResource("is between", bundle: #bundle)
            case .choice(let op, _): op.label
            case .flag: LocalizedStringResource("is", bundle: #bundle)
        }
    }

    public func valueSummary(choiceTitles: [String: String] = [:]) -> String {
        switch self {
            case .text(.isEmpty, _):
                ""
            case .text(_, let needle):
                needle
            case .number(_, let value):
                value.formatted(.number.precision(.fractionLength(0...2)))
            case .numberRange(let range):
                "\(range.lowerBound.formatted(.number.precision(.fractionLength(0...2)))) – \(range.upperBound.formatted(.number.precision(.fractionLength(0...2))))"
            case .date(_, let date):
                date.formatted(date: .abbreviated, time: .omitted)
            case .dateRange(let range):
                "\(range.lowerBound.formatted(date: .abbreviated, time: .omitted)) – \(range.upperBound.formatted(date: .abbreviated, time: .omitted))"
            case .choice(_, let selected):
                selected.sorted().map { id in choiceTitles[id] ?? id }.joined(separator: ", ")
            case .flag(let expected):
                String(localized: expected ? "True" : "False", bundle: .module)
        }
    }
}

@CasePathable
public enum FilterValue: Equatable, Hashable, Sendable {
    case text(String)
    case number(Double)
    case date(Date)
    case choice(String)
    case choices(Set<String>)
    case flag(Bool)
}

@CasePathable
public enum FilterFieldKind: Equatable, Sendable {
    case text
    case number(ClosedRange<Double>? = nil)
    case date(ClosedRange<Date>? = nil)
    case choice([OptionItem<String>])
    case flag

    public func defaultCondition(referenceDate: Date = Date()) -> FilterCondition {
        switch self {
            case .text: .text(.contains, "")
            case .number(let bounds): .number(.equal, bounds?.lowerBound ?? 0)
            case .date(let bounds): .date(.onDay, bounds?.lowerBound ?? referenceDate)
            case .choice(let options): .choice(.isAnyOf, options.first.map { first in [first.id] } ?? [])
            case .flag: .flag(true)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FilterFieldDescriptor<FieldID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: FieldID
    public let title: String
    public let systemImage: String?
    public let kind: FilterFieldKind

    public init(
        id: FieldID,
        title: String,
        kind: FilterFieldKind,
        systemImage: String? = nil,
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.systemImage = systemImage
    }

    public var choiceTitles: [String: String] {
        guard case .choice(let options) = kind else { return [:] }
        return Dictionary(options.map { option in (option.id, option.title) }, uniquingKeysWith: { first, _ in first })
    }
}

public struct FilterCriterion<FieldID: Hashable & Sendable>: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var fieldID: FieldID
    public var condition: FilterCondition
    public var isEnabled: Bool

    public init(
        fieldID: FieldID,
        condition: FilterCondition,
        isEnabled: Bool = true,
        id: UUID = UUID(),
    ) {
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

    public init(
        searchText: String = "",
        conjunction: FilterConjunction = .all,
        criteria: [FilterCriterion<FieldID>] = [],
    ) {
        self.searchText = searchText
        self.conjunction = conjunction
        self.criteria = criteria
    }

    public var isEmpty: Bool {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && activeCriteria.isEmpty
    }

    public var activeCriteria: [FilterCriterion<FieldID>] {
        criteria.filter(\.isEnabled)
    }

    public mutating func add(_ criterion: FilterCriterion<FieldID>) {
        criteria.append(criterion)
    }

    public mutating func remove(id: FilterCriterion<FieldID>.ID) {
        criteria.removeAll { criterion in criterion.id == id }
    }

    public mutating func clear() {
        searchText = ""
        criteria.removeAll()
    }
}

extension FilterQuery: Codable where FieldID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FilterEvaluator: Sendable {
    public static func matches(
        _ value: FilterValue,
        condition: FilterCondition,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> Bool {
        switch (value, condition) {
            case (.text(let candidate), .text(let op, let needle)):
                return matchesText(candidate, operator: op, needle: needle, locale: locale)

            case (.number(let candidate), .number(let op, let target)):
                return switch op {
                    case .equal: candidate == target
                    case .notEqual: candidate != target
                    case .lessThan: candidate < target
                    case .lessThanOrEqual: candidate <= target
                    case .greaterThan: candidate > target
                    case .greaterThanOrEqual: candidate >= target
                }

            case (.number(let candidate), .numberRange(let range)):
                return range.contains(candidate)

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

            case (.flag(let candidate), .flag(let expected)):
                return candidate == expected

            default:
                return false
        }
    }

    public static func matches<FieldID: Hashable & Sendable, Record>(
        _ record: Record,
        query: FilterQuery<FieldID>,
        valueForField: (Record, FieldID) -> FilterValue?,
        searchableText: (Record) -> String = { _ in "" },
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> Bool {
        let trimmedSearch = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let haystack = searchableText(record)
            guard haystack.range(of: trimmedSearch, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil else {
                return false
            }
        }
        let active = query.activeCriteria
        guard !active.isEmpty else { return true }
        let evaluate: (FilterCriterion<FieldID>) -> Bool = { criterion in
            guard let fieldValue = valueForField(record, criterion.fieldID) else { return false }
            return matches(fieldValue, condition: criterion.condition, calendar: calendar, locale: locale)
        }
        return switch query.conjunction {
            case .all: active.allSatisfy(evaluate)
            case .any: active.contains(where: evaluate)
        }
    }

    private static func matchesText(
        _ candidate: String,
        operator op: TextFilterOperator,
        needle: String,
        locale: Locale,
    ) -> Bool {
        let foldOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return switch op {
            case .isEmpty:
                candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .contains:
                needle.isEmpty || candidate.range(of: needle, options: foldOptions, locale: locale) != nil
            case .doesNotContain:
                needle.isEmpty || candidate.range(of: needle, options: foldOptions, locale: locale) == nil
            case .equals:
                candidate.compare(needle, options: foldOptions, locale: locale) == .orderedSame
            case .startsWith:
                needle.isEmpty || candidate.range(of: needle, options: foldOptions.union(.anchored), locale: locale) != nil
            case .endsWith:
                needle.isEmpty || candidate.range(of: needle, options: foldOptions.union([.anchored, .backwards]), locale: locale) != nil
        }
    }
}
