private import Algorithms
public import CasePaths
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import Search

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONDITIONS]

@CasePathable @dynamicMemberLookup public enum FilterCondition: Codable, Hashable, Sendable {
    @CasePathable @dynamicMemberLookup public enum Kind: Equatable, Sendable {
        case text
        case number(in: ClosedRange<Double>? = nil)
        case date(in: ClosedRange<Date>? = nil)
        case choice([Choice.Option])
        case flag

        func condition(on day: Date) -> FilterCondition {
            switch self {
            case .text: .text(Match())
            case .number(let bounds): .number(Comparison(.atLeast, bounds?.lowerBound ?? 0))
            case .date(let bounds): .date(bounds.map { Comparison(.atLeast, $0.lowerBound) } ?? Comparison(.atMost, day))
            case .choice: .choice(Choice())
            case .flag: .flag(true)
            }
        }
    }

    @MemberwiseInit(.public) public struct Match: Codable, Hashable, Sendable {
        public enum Relation: String, CaseIterable, Codable, Sendable { case contains, doesNotContain, equals, startsWith, endsWith, isEmpty }

        @Init(label: "_") public var relation: Relation = .contains
        @Init(label: "_") public var text: String = ""
    }

    public struct Comparison<Value: Comparable & Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
        public var relation: FilterRelation
        public private(set) var range: ClosedRange<Value>

        public init(_ relation: FilterRelation, _ value: Value) { (self.relation, range) = (relation, value...value) }

        public init(between range: ClosedRange<Value>) { (relation, self.range) = (.between, range) }

        public var value: Value {
            get { range.lowerBound }
            set { range = newValue...(relation == .between ? max(newValue, range.upperBound) : newValue) }
        }

        public var upperValue: Value {
            get { relation == .between ? range.upperBound : range.lowerBound }
            set { range = min(newValue, range.lowerBound)...newValue }
        }
    }

    @MemberwiseInit(.public) public struct Choice: Codable, Hashable, Sendable {
        @MemberwiseInit(.public) public struct Option: Identifiable, Equatable, Sendable {
            public let id: String
            public let title: LocalizedStringResource
            public var subtitle: LocalizedStringResource? = nil
            public var keywords: [String] = []
            public var icon: SymbolSource? = nil
            public var isDisabled: Bool = false
            public var children: [Self]? = nil
        }

        @Init(label: "_") public var options: Set<String> = []
        public var excludes: Bool = false
    }

    case text(Match)
    case number(Comparison<Double>)
    case date(Comparison<Date>)
    case period(DatePeriod)
    case choice(Choice)
    case flag(Bool)

    var traits: (admitsAll: Bool, acceptsMissingValue: Bool) {
        switch self {
        case .text(let text): (text.relation != .isEmpty && text.text.isEmpty, text.text.isEmpty || text.relation == .isEmpty || text.relation == .doesNotContain)
        case .number(let number): (false, number.relation == .notEqual)
        case .date(let date): (false, date.relation == .notEqual)
        case .choice(let choice): (choice.options.isEmpty, choice.excludes || choice.options.isEmpty)
        case .flag, .period: (false, false)
        }
    }
}

extension FilterCondition.Choice {
    fileprivate var predicate: Predicate<String> {
        let (options, included) = (options, !excludes)
        return #Predicate<String> { options.isEmpty || options.contains($0) == included }
    }
}

@CasePathable public enum DatePeriod: Codable, Hashable, Sendable {
    public enum Unit: String, CaseIterable, Codable, Sendable {
        case day, week, month, year

        var traits: (component: Calendar.Component, current: LocalizedStringResource, previous: LocalizedStringResource) {
            switch self {
            case .day: (.day, .init("is today", bundle: .module), .init("was yesterday", bundle: .module))
            case .week: (.weekOfYear, .init("is this week", bundle: .module), .init("was last week", bundle: .module))
            case .month: (.month, .init("is this month", bundle: .module), .init("was last month", bundle: .module))
            case .year: (.year, .init("is this year", bundle: .module), .init("was last year", bundle: .module))
            }
        }
    }

    case current(Unit)
    case previous(Unit)
    case trailing(Int = 7, Unit = .day)

    public func interval(at now: Date, in calendar: Calendar) -> DateInterval? {
        switch self {
        case .current(let unit): calendar.dateInterval(of: unit.traits.component, for: now)
        case .previous(let unit): calendar.date(byAdding: unit.traits.component, value: -1, to: now).flatMap { calendar.dateInterval(of: unit.traits.component, for: $0) }
        case .trailing(let count, let unit):
            calendar.dateInterval(of: .day, for: now).flatMap { today in
                calendar.date(byAdding: unit.traits.component, value: -max(1, count), to: today.end).flatMap { start in
                    calendar.dateInterval(of: .day, for: start).map { DateInterval(start: $0.start, end: today.end) }
                }
            }
        }
    }
}

public enum FilterRelation: String, CaseIterable, Codable, Sendable {
    case equal, notEqual, less, atMost, greater, atLeast, between

    var traits: (below: Bool, within: Bool, above: Bool, label: LocalizedStringResource, dateLabel: LocalizedStringResource) {
        switch self {
        case .equal: (false, true, false, .init("is", bundle: .module), .init("is on", bundle: .module))
        case .notEqual: (true, false, true, .init("is not", bundle: .module), .init("is not on", bundle: .module))
        case .less: (true, false, false, .init("is less than", bundle: .module), .init("is before", bundle: .module))
        case .atMost: (true, true, false, .init("is at most", bundle: .module), .init("is on or before", bundle: .module))
        case .greater: (false, false, true, .init("is greater than", bundle: .module), .init("is after", bundle: .module))
        case .atLeast: (false, true, true, .init("is at least", bundle: .module), .init("is on or after", bundle: .module))
        case .between: (false, true, false, .init("is between", bundle: .module), .init("is between", bundle: .module))
        }
    }

    public func predicate<Value: Comparable & Codable & Sendable>(from first: Value, through last: Value) -> Predicate<Value> {
        let (below, within, above, _, _) = traits
        return #Predicate<Value> { (below && $0 < first) || (within && first <= $0 && $0 <= last) || (above && last < $0) }
    }
}

private struct TextMatch: StandardPredicateExpression {
    let subject: PredicateExpressions.Variable<String>
    let match: FilterCondition.Match
    let locale: Locale

    func evaluate(_ bindings: PredicateBindings) throws(any Error) -> Bool {
        let value = try subject.evaluate(bindings)
        func find(_ anchoring: String.CompareOptions = []) -> Range<String.Index>? { value.range(of: match.text, options: anchoring.union([.caseInsensitive, .diacriticInsensitive]), locale: locale) }
        return switch match.relation {
        case .isEmpty: value.allSatisfy(\.isWhitespace)
        case _ where match.text.isEmpty: true
        case .contains: find() != nil
        case .doesNotContain: find() == nil
        case .startsWith: find(.anchored) != nil
        case .endsWith: find([.anchored, .backwards]) != nil
        case .equals: find(.anchored) == value.startIndex..<value.endIndex
        }
    }
}

// --- [FIELDS]

public protocol FilterValue: Codable, Sendable {
    static var filterKind: FilterCondition.Kind { get }

    static func predicate(for condition: FilterCondition, in calendar: Calendar, locale: Locale, at now: Date) -> Predicate<Self>?
}

extension FilterValue where Self: BinaryFloatingPoint {
    public static var filterKind: FilterCondition.Kind { .number() }

    public static func predicate(for condition: FilterCondition, in _: Calendar, locale _: Locale, at _: Date) -> Predicate<Self>? {
        condition.number.map { $0.relation.predicate(from: Self($0.value), through: Self($0.upperValue)) }
    }
}

extension FilterValue where Self: FixedWidthInteger {
    public static var filterKind: FilterCondition.Kind { .number() }

    public static func predicate(for condition: FilterCondition, in _: Calendar, locale _: Locale, at _: Date) -> Predicate<Self>? {
        condition.number.map { number in
            let (lower, upper) = (number.value.rounded(.up), number.upperValue.rounded(.down))
            let (first, last) = (Self(exactly: lower), Self(exactly: upper))
            return switch (first, last) {
            case (nil, _) where lower > 0: number.relation.traits.below ? .true : .false
            case (_, nil) where upper < 0: number.relation.traits.above ? .true : .false
            case (let first, let last): number.relation.predicate(from: first ?? .min, through: last ?? .max)
            }
        }
    }
}

public struct FilterField<Record, ID: Hashable & Sendable>: Identifiable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let kind: FilterCondition.Kind
    public let icon: SymbolSource?
    let predicate: @Sendable (FilterCondition, Calendar, Locale, Date) -> Predicate<Record>

    public init<Value: FilterValue>(_ title: LocalizedStringResource, id: ID, value: any KeyPath<Record, Value> & Sendable, kind: FilterCondition.Kind = Value.filterKind, icon: SymbolSource? = nil) {
        (self.id, self.title, self.kind, self.icon) = (id, title, kind, icon)
        predicate = { condition, calendar, locale, now in
            Value.predicate(for: condition, in: calendar, locale: locale, at: now).map { test in
                Predicate { record in PredicateExpressions.PredicateEvaluate(predicate: PredicateExpressions.Value(test), input: PredicateExpressions.build_KeyPath(root: record, keyPath: value)) }
            } ?? .false
        }
    }
}

// --- [QUERIES]

public struct FilterQuery<FieldID: Hashable & Sendable>: Hashable, Sendable {
    public enum Conjunction: String, CaseIterable, Codable, Sendable { case all, any }

    @MemberwiseInit(.public) public struct Criterion: Identifiable, Hashable, Sendable {
        @Init(default: UUID()) public let id: UUID
        public let fieldID: FieldID
        public var condition: FilterCondition
        public var isEnabled: Bool = true
        public var isLocked: Bool = false
    }

    public var searchText: String
    public var conjunction: Conjunction
    public var criteria: IdentifiedArrayOf<Criterion>

    public init(searchText: String = "", conjunction: Conjunction = .all, criteria: [Criterion] = []) {
        (self.searchText, self.conjunction, self.criteria) = (searchText, conjunction, IdentifiedArray(criteria, uniquingIDsWith: { first, _ in first }))
    }

    public var isEmpty: Bool { searchText.allSatisfy(\.isWhitespace) && criteria.allSatisfy(\.isLocked) }

    subscript(criterion: Criterion) -> Criterion {
        get { criteria[id: criterion.id] ?? criterion }
        set { criteria[id: criterion.id] = criteria[id: criterion.id].map { _ in newValue } }
    }

    public mutating func clear() { self = Self(conjunction: conjunction, criteria: criteria.filter(\.isLocked)) }

    public func predicate<Record>(over fields: some Sequence<FilterField<Record, FieldID>>, calendar: Calendar = .current, locale: Locale = .current, now: Date = .now) -> Predicate<Record> {
        let locale = locale.fixedForSearch
        let active = criteria.filter(\.isEnabled)
        let requested = Set(active.lazy.map(\.fieldID))
        let matches = fields.lazy.filter { requested.contains($0.id) }.uniqued(on: \.id).prefix(requested.count)
        let index = IdentifiedArray(uniqueElements: matches)
        let clauses = active.map { criterion in index[id: criterion.fieldID]?.predicate(criterion.condition, calendar, locale, now) ?? .false }
        return switch conjunction {
        case .any where !clauses.isEmpty: Predicate(any: clauses)
        case .any, .all: Predicate(all: clauses)
        }
    }

    public func filtered<Record>(
        _ records: some Sequence<Record>, over fields: some Sequence<FilterField<Record, FieldID>>, searching text: (Record) -> String, matching: SearchMatcher.Matching = .words,
        calendar: Calendar = .current, locale: Locale = .current, now: Date = .now
    ) throws(any Error) -> [Record] {
        let locale = locale.fixedForSearch
        let matcher = SearchMatcher(searchText, locale: locale, matching: matching, folding: .localizedSearch)
        let predicate = predicate(over: fields, calendar: calendar, locale: locale, now: now)
        return try matcher.withMatching { matches, _ in try records.filter { record in try predicate.evaluate(record) && (matcher.isEmpty || matches(text(record))) } }
    }
}

extension FilterQuery.Criterion: Codable where FieldID: Codable {}
extension FilterQuery: Codable where FieldID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String: FilterValue {
    public static var filterKind: FilterCondition.Kind { .text }

    public static func predicate(for condition: FilterCondition, in _: Calendar, locale: Locale, at _: Date) -> Predicate<Self>? {
        condition.text.map { match in Predicate { TextMatch(subject: $0, match: match, locale: locale) } } ?? condition.choice.map(\.predicate)
    }
}

extension Bool: FilterValue {
    public static var filterKind: FilterCondition.Kind { .flag }

    public static func predicate(for condition: FilterCondition, in _: Calendar, locale _: Locale, at _: Date) -> Predicate<Self>? {
        condition.flag.map { expected in #Predicate<Bool> { $0 == expected } }
    }
}

extension Date: FilterValue {
    public static var filterKind: FilterCondition.Kind { .date() }

    public static func predicate(for condition: FilterCondition, in calendar: Calendar, locale _: Locale, at now: Date) -> Predicate<Self>? {
        let day = { (date: Date) in calendar.dateInterval(of: .day, for: date) ?? DateInterval(start: date, duration: 0) }
        let compared = condition.date.map { ($0.relation, day($0.value).start, day($0.upperValue).end) }
        return (compared ?? condition.period?.interval(at: now, in: calendar).map { (.between, $0.start, $0.end) }).map { relation, start, end in
            relation.predicate(from: start, through: Date(timeIntervalSinceReferenceDate: end.timeIntervalSinceReferenceDate.nextDown))
        }
    }
}

extension Double: FilterValue {}
extension Int: FilterValue {}

extension Set: FilterValue where Element == String {
    public static var filterKind: FilterCondition.Kind { .choice([]) }

    public static func predicate(for condition: FilterCondition, in _: Calendar, locale _: Locale, at _: Date) -> Predicate<Self>? {
        condition.choice.map { choice in
            let (options, included) = (choice.options, !choice.excludes)
            return #Predicate<Set<String>> { options.isEmpty || $0.contains { options.contains($0) } == included }
        }
    }
}

extension Optional: FilterValue where Wrapped: FilterValue {
    public static var filterKind: FilterCondition.Kind { Wrapped.filterKind }

    public static func predicate(for condition: FilterCondition, in calendar: Calendar, locale: Locale, at now: Date) -> Predicate<Self>? {
        Wrapped.predicate(for: condition, in: calendar, locale: locale, at: now).map { test in
            Predicate { value in
                PredicateExpressions.build_NilCoalesce(
                    lhs: PredicateExpressions.build_flatMap(value) { PredicateExpressions.PredicateEvaluate(predicate: PredicateExpressions.Value(test), input: $0) },
                    rhs: PredicateExpressions.build_Arg(condition.traits.acceptsMissingValue))
            }
        }
    }
}
