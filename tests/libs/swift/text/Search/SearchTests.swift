internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import Search
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let locale = Locale(identifier: "en_US_POSIX")

private let catalog: [SearchableCandidate] = [
    .init(title: "Zeta", subtitle: "Run open window"), .init(title: "Alpha", keywords: ["open"]), .init(title: "o__p__e__n"), .init(title: "o_p_e_n"), .init(title: "n"), .init(title: "Reopen Window"),
    .init(title: "Open Window"), .init(title: "Open"), .init(title: "Unrelated")
]

private func emphasized(_ text: String, _ ranges: [Range<String.Index>]?) -> [String]? { ranges?.map { String(text[$0]) } }

private func shows(_ query: String, in candidate: SearchableCandidate, matching: SearchMatcher.Matching, folding: String.CompareOptions) -> Bool {
    func folded(_ text: String) -> String { text.folding(options: folding, locale: locale).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    func words(_ text: String) -> [Substring] { text.split { !$0.isLetter && !$0.isNumber } }
    let (phrase, title, others) = (folded(query), folded(candidate.title), (candidate.keywords + [candidate.subtitle ?? ""]).map(folded))
    let wanted = words(phrase)
    let inPhrase = phrase.isEmpty || title.contains(phrase) || ((matching == .phrase || wanted.isEmpty) && others.contains { $0.contains(phrase) })
    var starts = ([title] + others).flatMap(words)
    let inWords = wanted.sorted { first, second in first.count > second.count }.allSatisfy { word in starts.firstIndex { $0.hasPrefix(word) }.map { starts.remove(at: $0) } != nil }
    var rest = title[...]
    let inLetters = wanted.joined().allSatisfy { letter in
        rest.firstIndex(of: letter).map { index in
            rest = rest[title.index(after: index)...]
            return true
        } ?? false
    }
    return inPhrase || (!wanted.isEmpty && matching != .phrase && (inWords || (matching == .fuzzy && inLetters)))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SearchTests {
    @Test(
        arguments: [
            (.fuzzy, ["Open", "Open Window", "Reopen Window", "Alpha", "o_p_e_n", "o__p__e__n", "Zeta"]), (.words, ["Open", "Open Window", "Reopen Window", "Alpha", "Zeta"]),
            (.phrase, ["Open", "Open Window", "Reopen Window", "Alpha", "Zeta"])
        ] as [(SearchMatcher.Matching, [String])]) func ordersResultsByMatchTierAndGap(matching: SearchMatcher.Matching, titles: [String])
    {
        let matcher = SearchMatcher("open", locale: locale, matching: matching)
        expectNoDifference(matcher.ranked(catalog, candidate: \.self).map(\.title), titles)
        expectNoDifference(matcher.ranked(catalog, limit: 3, candidate: \.self).map(\.title), Array(titles.prefix(3)))
        expectNoDifference(SearchIndex(catalog, locale: locale, candidate: \.self).ranked("open", matching: matching).map(\.title), titles)
    }

    @Test(arguments: [("app", ["App", "app.fill", "Apple Terminal", "Plus App", "Big Apple", "Kidnapper"]), ("in", ["In Page", "Inside", "Domain in Use", "Pain"]), ("設定", ["設定", "設定を開く", "日本語設定"])])
    func ranksAHitByTheEndsOfItsWord(query: String, titles: [String]) { expectNoDifference(SearchMatcher(query, locale: locale).ranked(titles.reversed()) { SearchableCandidate(title: $0) }, titles) }

    @Test(arguments: [("app-fill", ["app.fill", "App Fill", "fill_app"]), ("app.fill", ["app-fill"]), ("c++", ["C++ Guide", "C Guide"]), ("++", ["C++ Guide"]), ("⌘", ["Press ⌘"])])
    func readsAnySeparatorAsTheEndOfAWord(query: String, titles: [String]) {
        expectNoDifference(SearchMatcher(query, locale: locale).ranked(["Unrelated"] + titles) { SearchableCandidate(title: $0) }, titles)
    }

    @Test(
        arguments: [
            ("new win", .phrase, "New Window", true), ("new win", .phrase, "Window, New", false), ("new win", .words, "Window, New", true), ("nw", .words, "New Window", false),
            ("nw", .fuzzy, "New Window", true), ("ew", .words, "New", true), ("ew indow", .words, "New Window", false), ("open open", .words, "Open Window", false),
            ("open open", .words, "Open Open", true), ("op open", .words, "Open Op", true)
        ] as [(String, SearchMatcher.Matching, String, Bool)]) func matchesByItsMode(query: String, matching: SearchMatcher.Matching, title: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: locale, matching: matching).matches(title), matches) }

    @Test(arguments: [
        ("ab", "a____a_b", 5, ["a", "b"]), ("ab", "a_b a___b", 0, ["a", "b"]), ("ab", "a_b a_b", 0, ["a", "b"]), ("ab", "xaab", 2, ["ab"]), ("open", "Reopen", 2, ["open"]),
        ("win new", "New Window", 0, ["New", "Win"])
    ]) func emphasizesTheTightestMatch(query: String, title: String, offset: Int, parts: [String]) {
        let match = SearchMatcher(query, locale: locale).match(SearchableCandidate(title: title))
        expectNoDifference(emphasized(title, match?.title), parts)
        expectNoDifference(match?.title.first?.lowerBound, title.index(title.startIndex, offsetBy: offset))
    }

    @Test(arguments: [
        ("cafe", "  Ｃａｆé   Menu  ", ["Ｃａｆé"]), ("cafe menu", "  Ｃａｆé   Menu  ", ["Ｃａｆé   Menu"]), ("ff", "ﬀ" + String(repeating: "x", count: 64), ["ﬀ"]), ("menu", "Ｃａｆé\u{3000}\tMenu", ["Menu"]),
        ("open file", "Open \u{200E} File", ["Open \u{200E} File"])
    ]) func emphasizesTheSourceOfFoldedText(query: String, title: String, parts: [String]) {
        let matcher = SearchMatcher(query, locale: locale, matching: .phrase)
        expectNoDifference(emphasized(title, SearchMatcher(query, locale: locale).match(SearchableCandidate(title: title))?.title), parts)
        expectNoDifference(emphasized(title, matcher.match(SearchableCandidate(title: "Editor", subtitle: title))?.subtitle), parts)
        expectNoDifference(SearchIndex([title], locale: locale) { SearchableCandidate(title: $0) }.ranked(query, matching: .phrase), [title])
    }

    @Test func spreadsItsWordsOverTitleKeywordsAndSubtitle() {
        let matcher = SearchMatcher("new win tab", locale: locale)
        let match = matcher.match(SearchableCandidate(title: "New Editor", keywords: ["tabbed"], subtitle: "Open Window"))
        expectNoDifference(emphasized("New Editor", match?.title), ["New"])
        expectNoDifference(emphasized("Open Window", match?.subtitle), ["Win"])
        expectNoDifference(matcher.match(SearchableCandidate(title: "New Editor", subtitle: "Open Window")), nil)
    }

    @Test func emphasizesTheTitleBesideAKeywordAndASubtitleOfMoreLines() {
        let match = SearchMatcher("new tab", locale: locale).match(SearchableCandidate(title: "New Editor", keywords: ["tabbed"]))
        expectNoDifference(emphasized("New Editor", match?.title), ["New"])
        let lines = "First\n\u{301}line of menu"
        expectNoDifference(emphasized(lines, SearchMatcher("menu", locale: locale).match(SearchableCandidate(title: "Editor", subtitle: lines))?.subtitle), ["menu"])
    }

    @Test(arguments: [
        ("ntw", "en", ["New Tab Window", "Antiwar Poster"]), ("cp", "en", ["Command Palette", "Clip"]),
        ("\u{4EAC}\u{90FD}", "ja", ["\u{53E4}\u{90FD}\u{4EAC}\u{90FD}", "\u{6771}\u{4EAC}\u{90FD}\u{5E81}"])
    ]) func ranksTheStartsOfWordsBeforeTheirInside(query: String, language: String, titles: [String]) {
        expectNoDifference(SearchMatcher(query, locale: Locale(identifier: language)).ranked(titles.reversed()) { SearchableCandidate(title: $0) }, titles)
        expectNoDifference(SearchIndex(titles.reversed(), locale: Locale(identifier: language)) { SearchableCandidate(title: $0) }.ranked(query), titles)
    }

    @Test func splitsATitleOfIdeographsInTheLanguageOfItsLocale() {
        let japanese = SearchMatcher("\u{958B}\u{9589} \u{8A2D}\u{5B9A}", locale: Locale(identifier: "ja"), matching: .words)
        #expect(japanese.matches("\u{8A2D}\u{5B9A}\u{753B}\u{9762}\u{958B}\u{9589}"))
    }

    @Test(
        arguments: [
            ("\u{645}\u{62D}\u{645}\u{62F}", "\u{645}\u{64F}\u{62D}\u{64E}\u{645}\u{651}\u{64E}\u{62F}", "ar", true),
            ("\u{5E9}\u{5DC}\u{5D5}\u{5DD}", "\u{5E9}\u{5C1}\u{5B8}\u{5DC}\u{5D5}\u{5B9}\u{5DD}", "he", true),
            ("\u{645}\u{6CC}\u{62E}\u{648}\u{627}\u{647}\u{645}", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}", "fa", true), ("\u{2764}", "\u{2764}\u{FE0F}", "en", true),
            ("\u{1F1F8}\u{1F1F8}", "\u{1F1FA}\u{1F1F8}\u{1F1F8}\u{1F1F8}", "en", true), ("\u{30AC}\u{30A4}\u{30C9}", "\u{FF76}\u{FF9E}\u{FF72}\u{FF84}\u{FF9E}", "ja", true),
            ("install", "Install Update", "tr", true), ("open file", "Open\u{200E} File", "en", true), ("\u{E01}\u{E34}\u{E19}", "\u{E01}\u{E31}\u{E19}", "th", false)
        ] as [(String, String, String, Bool)]) func readsPastPointsMarksAndWidthsAlone(query: String, title: String, language: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: Locale(identifier: language), matching: .phrase).matches(title), matches) }

    @Test func matchesEverythingForABlankQuery() {
        let empty = SearchMatcher("   ", locale: locale)
        #expect(empty.isEmpty)
        expectNoDifference(empty.ranked(catalog, limit: 2, candidate: \.self), Array(catalog.prefix(2)))
        expectNoDifference(SearchIndex(catalog, locale: locale, candidate: \.self).ranked("   "), catalog)
        expectNoDifference(empty.match(SearchableCandidate(title: "Anything"))?.title, [])
    }

    @Test(arguments: [nil, -1, 0, 1, 2, 100] as [Int?]) func keepsTheOrderOfEqualHitsUnderALimit(limit: Int?) {
        let titles = ["Reopen", "Open B", "Open A", "Closed", "Open"]
        let expected = ["Open", "Open B", "Open A", "Reopen"]
        expectNoDifference(SearchMatcher("open", locale: locale).ranked(titles, limit: limit) { SearchableCandidate(title: $0) }, Array(expected.prefix(max(0, limit ?? expected.count))))
    }

    @Test(arguments: [Int.max, 10_000_000_000]) func ranksAListUnderALimitNoMemoryHolds(limit: Int) {
        let titles = (0..<400).map { index in "Open \(index)" }
        expectNoDifference(SearchMatcher("open", locale: locale).ranked(titles, limit: limit) { SearchableCandidate(title: $0) }, titles)
        expectNoDifference(SearchIndex(titles, locale: locale) { SearchableCandidate(title: $0) }.ranked("open", limit: limit), titles)
    }
}

struct SearchIndexTests {
    @Test func findsWhatAMatcherFindsInItsOrder() async {
        let text = Gen.element(of: ["a", "B", "1", " ", ".", "\u{E9}", "e\u{301}", "ｂ", "+"]).array(of: 0...6).map { parts in parts.compactMap(\.self).joined() }
        let candidate = zip(text, text.array(of: 0...2), text).map { title, keywords, subtitle in SearchableCandidate(title: title, keywords: keywords, subtitle: subtitle) }
        await propertyCheck(
            input: candidate.array(of: 0...8), text, Gen.element(of: [[], [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]] as [String.CompareOptions]),
            perform: { candidates, query, folding in
                let folding = folding ?? []
                [SearchMatcher.Matching.phrase, .words, .fuzzy].forEach { matching in
                    let matcher = SearchMatcher(query, locale: locale, matching: matching, folding: folding)
                    let matches = candidates.compactMap { candidate in matcher.match(candidate).map { (candidate: candidate, distance: $0.distance) } }
                    let hits = matches.sorted { left, right in left.distance < right.distance }.map(\.candidate)
                    expectNoDifference(SearchIndex(candidates, locale: locale, folding: folding, candidate: \.self).ranked(query, matching: matching), hits)
                    expectNoDifference(hits.isEmpty, !candidates.contains { shows(query, in: $0, matching: matching, folding: folding) })
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [("\u{E9}", "ae\u{301}a", true), ("e\u{301}", "a\u{E9}a", true), ("e", "e\u{301}", false), ("x", "x\u{302}", false), ("x", "x\u{302}ax", true)]) func readsALetterAndItsMarksAsOne(
        query: String, title: String, matches: Bool
    ) {
        let index = SearchIndex([title], locale: locale, folding: []) { SearchableCandidate(title: $0) }
        expectNoDifference(index.ranked(query, matching: .phrase).isEmpty, !matches)
        expectNoDifference(SearchMatcher(query, locale: locale, matching: .phrase, folding: []).matches(title), matches)
    }

    @Test func leavesOutWhatItsCallerExcludesBeforeItsLimit() {
        let index = SearchIndex(["Open", "Open A", "Open B"], locale: locale) { SearchableCandidate(title: $0) }
        expectNoDifference(index.ranked("open", limit: 1) { $0 != "Open" }, ["Open A"])
        expectNoDifference(SearchIndex(["Open", "Open A"], locale: locale) { $0 == "Open" ? nil : SearchableCandidate(title: $0) }.ranked("open"), ["Open A"])
    }

    @Test func findsByMeaningBehindEveryMatchOfLetters() async throws {
        let meaning = try #require(
            await SearchMeaning(SearchIndex(["Export Invoice", "Larger Text", "Bigger Text Files", "Close Window"], locale: Locale(identifier: "en")) { SearchableCandidate(title: $0) }))
        let (near, spelled) = await (meaning.ranked("bigger text", limit: 2), meaning.ranked("bigger text", within: -1))
        expectNoDifference(near, ["Bigger Text Files", "Larger Text"])
        expectNoDifference(spelled, ["Bigger Text Files"])
        let (others, all) = await (meaning.ranked("bigger text", limit: 1) { !$0.hasPrefix("Bigger") }, meaning.ranked("", limit: 1))
        expectNoDifference(others, ["Larger Text"])
        expectNoDifference(all, ["Export Invoice"])
    }

    @Test func hasNoMeaningWithoutSentencesOrForACancelledTask() async {
        let unspoken = await SearchMeaning(SearchIndex(["Open"], locale: Locale(identifier: "tlh")) { SearchableCandidate(title: $0) })
        #expect(unspoken == nil)
        let task = Task {
            _ = await AsyncStream<Int> { _ in }.first { _ in true }
            return await SearchMeaning(SearchIndex(["Open"], locale: Locale(identifier: "en")) { SearchableCandidate(title: $0) }) == nil
        }
        task.cancel()
        let isEmpty = await task.value
        #expect(isEmpty)
    }
}
