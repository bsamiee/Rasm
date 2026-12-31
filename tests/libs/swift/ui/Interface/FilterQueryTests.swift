internal import CustomDump
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Field: String, CaseIterable, Codable, Sendable { case title, score, ratio, due, status, tags, done }

private struct Record: Sendable {
    static let fields: [FilterField<Self, Field>] = [
        FilterField("Title", id: .title, value: \.title), FilterField("Score", id: .score, value: \.score), FilterField("Ratio", id: .ratio, value: \.ratio),
        FilterField("Due", id: .due, value: \.due), FilterField("Status", id: .status, value: \.status, kind: .choice([])), FilterField("Tags", id: .tags, value: \.tags),
        FilterField("Done", id: .done, value: \.done)
    ]

    let title: String
    let score: Int
    let ratio: Double
    let due: Date?
    let status: String?
    let tags: Set<String>
    let done: Bool
}

private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
}()

private let records = [
    Record(title: "Café Launch", score: 5, ratio: 0.5, due: day(0, hour: 9), status: "open", tags: ["swift", "ui"], done: false),
    Record(title: "Legacy Audit", score: 4, ratio: 0.25, due: nil, status: "closed", tags: [], done: true)
]

private func day(_ offset: Double, hour: Double = 0) -> Date { calendar.startOfDay(for: .testEpoch).addingTimeInterval(offset * 86_400 + hour * 3_600) }

// --- [TESTS] ---------------------------------------------------------------------------

struct FilterQueryTests {
    @Test(
        arguments: [
            (.title, .text(.init(.contains, "cafe")), [true, false]), (.title, .text(.init(.doesNotContain, "cafe")), [false, true]), (.title, .text(.init(.equals, "CAFE launch")), [true, false]),
            (.title, .text(.init(.equals, "cafe")), [false, false]), (.title, .text(.init(.startsWith, "CAFE")), [true, false]), (.title, .text(.init(.endsWith, "audit")), [false, true]),
            (.title, .text(.init(.isEmpty)), [false, false]), (.title, .text(.init(.contains, "")), [true, true]), (.score, .number(.init(.equal, 5)), [true, false]),
            (.score, .number(.init(.equal, 4.5)), [false, false]), (.score, .number(.init(.notEqual, 4.5)), [true, true]), (.score, .number(.init(.less, 4.5)), [false, true]),
            (.score, .number(.init(.atMost, 4.5)), [false, true]), (.score, .number(.init(.greater, 4.5)), [true, false]), (.score, .number(.init(.atLeast, 4.5)), [true, false]),
            (.score, .number(.init(.atMost, 4)), [false, true]), (.score, .number(.init(.greater, 4)), [true, false]), (.score, .number(.init(.atLeast, 5)), [true, false]),
            (.score, .number(.init(between: 4.2...5)), [true, false]), (.score, .number(.init(between: 4.5...Double.greatestFiniteMagnitude)), [true, false]),
            (.score, .number(.init(between: -Double.greatestFiniteMagnitude...4.5)), [false, true]), (.ratio, .number(.init(between: 0.25...0.3)), [false, true]),
            (.due, .date(.init(.equal, day(0, hour: 23))), [true, false]), (.due, .date(.init(.notEqual, day(0))), [false, true]), (.due, .date(.init(.less, day(0, hour: 23))), [false, false]),
            (.due, .date(.init(.less, day(1))), [true, false]), (.due, .date(.init(.greater, day(0))), [false, false]), (.due, .date(.init(.atMost, day(0))), [true, false]),
            (.due, .date(.init(between: day(-1)...day(0))), [true, false]), (.due, .date(.init(between: day(-2)...day(-1))), [false, false]), (.status, .choice(.init(["open"])), [true, false]),
            (.status, .choice(.init(["open"], excludes: true)), [false, true]), (.status, .choice(.init()), [true, true]), (.tags, .choice(.init(["ui"])), [true, false]),
            (.tags, .choice(.init(["ui"], excludes: true)), [false, true]), (.done, .flag(true), [false, true]), (.done, .number(.init(.equal, 1)), [false, false])
        ] as [(Field, FilterCondition, [Bool])]) private func conditionsAdmitAndRefuseByTheirRelation(field: Field, condition: FilterCondition, admitted: [Bool]) throws
    {
        let predicate = FilterQuery<Field>(criteria: [.init(fieldID: field, condition: condition)]).predicate(
            over: Record.fields, calendar: calendar, locale: Locale(identifier: "en_US"), now: .testEpoch)
        expectNoDifference(try records.map(predicate.evaluate), admitted)
    }

    @Test(arguments: [
        (DatePeriod.current(.day), day(0), day(1)), (.previous(.day), day(-1), day(0)), (.trailing(7, .day), day(-6), day(1)), (.trailing(0, .day), day(0), day(1)),
        (.previous(.month), day(-31), day(0)), (.current(.year), day(0), day(365))
    ]) func periodsFollowTheDayTheyAreAskedOn(period: DatePeriod, start: Date, end: Date) throws {
        let interval = try #require(period.interval(at: day(0, hour: 15), in: calendar))
        expectNoDifference([interval.start, interval.end], [start, end])
        let predicate = FilterQuery<Field>(criteria: [.init(fieldID: .due, condition: .period(period))]).predicate(over: Record.fields, calendar: calendar, now: day(0, hour: 15))
        expectNoDifference(try records.map(predicate.evaluate), [start <= day(0, hour: 9) && day(0, hour: 9) < end, false])
    }

    @Test(arguments: [(FilterRelation.equal, [false, true]), (.notEqual, [true, false]), (.greater, [true, false]), (.atMost, [false, true]), (.between, [true, true])])
    func anotherRelationReadsTheNumberOnShowAlone(relation: FilterRelation, admitted: [Bool]) throws {
        var comparison = FilterCondition.Comparison(between: 4.0...5.0)
        comparison.relation = relation
        let predicate = FilterQuery<Field>(criteria: [.init(fieldID: .score, condition: .number(comparison))]).predicate(over: Record.fields, calendar: calendar)
        expectNoDifference(try records.map(predicate.evaluate), admitted)
    }

    @Test func aLateEditOfARemovedCriterionChangesNoOther() {
        let (gone, kept) = (FilterQuery<Field>.Criterion(fieldID: .title, condition: .text(.init())), FilterQuery<Field>.Criterion(fieldID: .done, condition: .flag(true)))
        var query = FilterQuery<Field>(criteria: [gone, kept])
        query[kept].condition = .flag(false)
        query.criteria.remove(id: gone.id)
        query[gone].condition = .text(.init(.contains, "late"))
        expectNoDifference(query.criteria.map(\.condition), [.flag(false)])
    }

    @Test func aLockedCriterionOutlivesClear() {
        var query = FilterQuery<Field>(searchText: "a", criteria: [.init(fieldID: .done, condition: .flag(true), isLocked: true), .init(fieldID: .score, condition: .number(.init(.less, 1)))])
        query.clear()
        expectNoDifference(query.criteria.map(\.fieldID), [.done])
        #expect(query.isEmpty)
    }

    @Test func criteriaCombineByAllOrAnyAndSkipThoseTurnedOff() throws {
        let (done, high) = (FilterQuery<Field>.Criterion(fieldID: .done, condition: .flag(true)), FilterQuery<Field>.Criterion(fieldID: .score, condition: .number(.init(.greater, 4))))
        let off = FilterQuery<Field>.Criterion(fieldID: .score, condition: .number(.init(.less, 0)), isEnabled: false)
        let queries = [FilterQuery(criteria: [done, high]), FilterQuery(conjunction: .any, criteria: [done, high]), FilterQuery(criteria: [high, off]), FilterQuery(conjunction: .any, criteria: [off])]
        let titles = try queries.map { query in try query.filtered(records, over: Record.fields, searching: \.title, calendar: calendar).map(\.title) }
        expectNoDifference(titles, [[], ["Café Launch", "Legacy Audit"], ["Café Launch"], ["Café Launch", "Legacy Audit"]])
    }

    @Test func aStoredQueryFiltersTheSameRecords() throws {
        let query = FilterQuery<Field>(searchText: "launch", criteria: [.init(fieldID: .due, condition: .date(.init(between: day(0)...day(1))))])
        let stored = try JSONDecoder().decode(FilterQuery<Field>.self, from: JSONEncoder().encode(query))
        expectNoDifference(stored, query)
        expectNoDifference(try stored.filtered(records, over: Record.fields, searching: \.title, calendar: calendar).map(\.title), ["Café Launch"])
    }

    @Test(arguments: [(FilterCondition.Comparison(between: 2.0...4.0), 1.0...4.0), (FilterCondition.Comparison(.less, 2.0), 1.0...1.0)]) func movingOneEndCarriesTheOther(
        start: FilterCondition.Comparison<Double>, lowered: ClosedRange<Double>
    ) {
        var (up, down) = (start, start)
        up.value = 5
        down.value = 1
        expectNoDifference([up.range, down.range], [5...5, lowered])
    }

    @Test(arguments: [(.less, .greatestFiniteMagnitude, true), (.equal, 9_223_372_036_854_775_808, false), (.greater, -.greatestFiniteMagnitude, true)] as [(FilterRelation, Double, Bool)])
    func theLargestIntegerIsComparedWithoutRounding(relation: FilterRelation, limit: Double, isAdmitted: Bool) throws {
        let record = Record(title: "", score: .max, ratio: 0, due: nil, status: "", tags: [], done: false)
        let predicate = FilterQuery<Field>(criteria: [.init(fieldID: .score, condition: .number(.init(relation, limit)))]).predicate(over: Record.fields, calendar: calendar)
        expectNoDifference(try predicate.evaluate(record), isAdmitted)
    }

    @Test(arguments: [
        (FilterCondition.Match.Relation.equals, "I", [true, false, true]), (.contains, "xIx", [true, false, true]), (.doesNotContain, "xIx", [false, true, false]),
        (.startsWith, "Ix", [true, false, true]), (.endsWith, "xI", [true, false, true]), (.startsWith, "xI", [false, false, false]), (.endsWith, "Ix", [false, false, false])
    ]) func aLetterMatchesByTheCaseRulesOfItsLanguage(relation: FilterCondition.Match.Relation, title: String, expected: [Bool]) throws {
        let sample = Record(title: title, score: 0, ratio: 0, due: nil, status: title, tags: [], done: false)
        try [Field.title, .status].forEach { field in
            let cases = [("en_US", "i"), ("tr_TR", "i"), ("tr_TR", "ı")].map { identifier, text in
                (FilterQuery<Field>(criteria: [.init(fieldID: field, condition: .text(.init(relation, text)))]), Locale(identifier: identifier))
            }
            let predicates = cases.map { query, locale in query.predicate(over: Record.fields, calendar: calendar, locale: locale, now: .testEpoch) }
            let found = try cases.map { query, locale in try query.filtered([sample], over: Record.fields, searching: \.title, calendar: calendar, locale: locale, now: .testEpoch).count }
            expectNoDifference(found, expected.map { $0 ? 1 : 0 })
            expectNoDifference(try predicates.map { predicate in try predicate.evaluate(sample) }, expected)
        }
    }

    @Test(arguments: [(FilterCondition.Match(.isEmpty), [true, true, true, false]), (.init(.equals, ""), [true, true, true, true]), (.init(.doesNotContain, "x"), [true, true, true, false])])
    func anEmptyCriterionAndAnEmptyFieldHaveDifferentMeanings(match: FilterCondition.Match, expected: [Bool]) throws {
        let query = FilterQuery<Field>(criteria: [.init(fieldID: .status, condition: .text(match))])
        let predicate = query.predicate(over: Record.fields, calendar: calendar, locale: Locale(identifier: "en_US"), now: .testEpoch)
        let samples = [nil, "", " \t", "x"].map { status in Record(title: "", score: 0, ratio: 0, due: nil, status: status, tags: [], done: false) }
        expectNoDifference(try samples.map { sample in try predicate.evaluate(sample) }, expected)
    }

    @Test(arguments: [(" \n", [], [5]), ("audit", [5], []), ("launch", [5], [5])] as [(String, [Int], [Int])]) func searchReadsOnlyEligibleRecordsWhenThereAreWords(
        text: String, reads: [Int], matches: [Int]
    ) throws {
        let query = FilterQuery<Field>(searchText: text, criteria: [.init(fieldID: .done, condition: .flag(false))])
        var visited: [Int] = []
        let results = try query.filtered(
            records, over: Record.fields,
            searching: { record in
                visited.append(record.score)
                return record.title
            }, calendar: calendar, locale: Locale(identifier: "en_US"), now: .testEpoch)
        expectNoDifference(visited, reads)
        expectNoDifference(results.map(\.score), matches)
    }

    @Test(arguments: [("en_US", ["Istanbul", "İzmir"]), ("tr_TR", ["İzmir"])]) func aSearchFollowsTheCaseRulesOfItsLanguage(locale: String, found: [String]) throws {
        let places = ["Istanbul", "İzmir"].map { name in Record(title: name, score: 0, ratio: 0, due: nil, status: "", tags: [], done: false) }
        let matches = try FilterQuery<Field>(searchText: "i").filtered(places, over: Record.fields, searching: \.title, calendar: calendar, locale: Locale(identifier: locale))
        expectNoDifference(matches.map(\.title), found)
    }
}
