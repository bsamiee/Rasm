import Accessibility
import Algorithms
import Foundation
import Observation
import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum OptionFocus<Option: Hashable>: Hashable {
    case search
    case disclosure
    case option(Option)
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let searchComparison: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
private let commandModifiers: EventModifiers = [.command, .control, .option, .shift]

// --- [MODELS] --------------------------------------------------------------------------

@MainActor @Observable private final class OptionHighlight<Option: Hashable> {
    var option: Option?

    nonisolated init() {}

    func current(in results: OptionResults<Option>) -> Option? {
        option.flatMap(results.option(for:))
    }

    func move(_ press: KeyPress, in results: OptionResults<Option>, title: (Option) -> String) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: commandModifiers) else { return .ignored }
        let options = results.identifiers
        let forward = press.key == .downArrow
        let index = option.flatMap { options.firstIndex(of: $0) }.map { $0 + (forward ? 1 : -1) }
        let adjacent = index.flatMap { options.indices.contains($0) ? options[$0] : nil }
        let identifier = adjacent ?? (forward ? options.first : options.last)
        guard let next = identifier.flatMap(results.option(for:)) else { return .ignored }
        if option != next {
            option = next
            AccessibilityNotification.Announcement(title(next)).post()
        }
        return .handled
    }
}

private struct OptionResults<Option: Hashable> {
    let candidates: OrderedSet<Option>
    let offsets: OrderedDictionary<Option, Int>?

    var identifiers: OrderedSet<Option> { offsets?.keys ?? candidates }

    var options: some RandomAccessCollection<Option> {
        let offsets = offsets?.values
        return identifiers.indices.lazy.map { candidates[offsets?[$0] ?? $0] }
    }

    func option(for identifier: Option) -> Option? {
        let index = if let offsets { offsets[identifier] } else { candidates.firstIndex(of: identifier) }
        return index.map { candidates[$0] }
    }
}

@MainActor private final class OptionRanking<Option: Hashable> {
    // --- [INPUT]

    private struct Input: Equatable {
        let candidates: OrderedSet<Option>
        let titles: [String]
        let query: String
        let locale: Locale
        let pinned: Set<Option>?
    }

    private var ranked: (input: Input, offsets: OrderedDictionary<Option, Int>)?

    nonisolated init() {}

    // --- [RANKING]

    func results(
        in candidates: OrderedSet<Option>,
        matching query: String,
        locale: Locale,
        pinned: Set<Option>? = nil,
        title: (Option) -> String,
    ) -> OptionResults<Option> {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty || pinned?.isEmpty == false else {
            ranked = nil
            return OptionResults(candidates: candidates, offsets: nil)
        }
        let titles = needle.isEmpty ? [] : candidates.map(title)
        let input = Input(candidates: candidates, titles: titles, query: needle, locale: locale, pinned: pinned)
        if let ranked, ranked.input == input { return OptionResults(candidates: candidates, offsets: ranked.offsets) }
        let groups: [[Int]]
        if let pinned {
            let matches = candidates.indices.filter { index in
                needle.isEmpty || titles[index].range(of: needle, options: searchComparison, locale: locale) != nil
            }
            let (unpinned, pinned) = matches.partitioned(by: { pinned.contains(candidates[$0]) })
            groups = [pinned, unpinned]
        } else {
            groups = Self.rank(input)
        }
        let offsets = OrderedDictionary(uncheckedUniqueKeysWithValues: groups.joined().lazy.map { (candidates[$0], $0) })
        ranked = (input, offsets)
        return OptionResults(candidates: candidates, offsets: offsets)
    }

    private static func rank(_ input: Input) -> [[Int]] {
        let anchored = searchComparison.union(.anchored)
        var exact: [Int] = []
        var prefixed: [Int] = []
        var wordPrefixed: [Int] = []
        var contained: [Int] = []
        for (index, text) in input.titles.enumerated() {
            guard let match = text.range(of: input.query, options: searchComparison, locale: input.locale) else { continue }
            if match.lowerBound == text.startIndex {
                if match.upperBound == text.endIndex { exact.append(index) } else { prefixed.append(index) }
                continue
            }
            var beginsWord = false
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, word, _, stop in
                let range = word.lowerBound..<text.endIndex
                guard text.range(of: input.query, options: anchored, range: range, locale: input.locale) != nil else { return }
                beginsWord = true
                stop = true
            }
            if beginsWord { wordPrefixed.append(index) } else { contained.append(index) }
        }
        return [exact, prefixed, wordPrefixed, contained]
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SearchPicker<Option: Hashable, Row: View>: View {
    // --- [PRESENTATION]

    public enum Selection: ~Sendable {
        case single(Binding<Option?>)
        case multiple(Binding<Set<Option>>)

        @MainActor var values: Set<Option> {
            switch self {
                case .single(let value): value.wrappedValue.map { [$0] } ?? []
                case .multiple(let values): values.wrappedValue
            }
        }
    }

    public enum Summary: Sendable {
        case titles
        case count
        case chips(maximum: Int)
    }

    public enum Presentation: Sendable {
        case popover(Summary)
        case inline
    }

    private let title: Text
    private let options: OrderedSet<Option>
    private let pinned: Set<Option>?
    private let selection: Selection
    private let presentation: Presentation
    private let optionTitle: (Option) -> String
    private let row: (Option) -> Row

    @Environment(\.locale) private var locale
    @State private var isPresented = false
    @State private var query = ""
    @State private var highlight = OptionHighlight<Option>()
    @State private var ranking = OptionRanking<Option>()

    public init(
        _ title: Text,
        options: some Sequence<Option>,
        selection: Selection,
        presentation: Presentation = .popover(.titles),
        optionTitle: @escaping (Option) -> String,
        @ContentBuilder row: @escaping (Option) -> Row,
    ) {
        self.init(title, options: options, pinned: nil, selection: selection, presentation: presentation, optionTitle: optionTitle, row: row)
    }

    init(
        _ title: Text,
        options: some Sequence<Option>,
        pinned: Set<Option>?,
        selection: Selection,
        presentation: Presentation = .popover(.titles),
        optionTitle: @escaping (Option) -> String,
        @ContentBuilder row: @escaping (Option) -> Row,
    ) {
        self.title = title
        self.options = OrderedSet(options)
        self.pinned = pinned
        self.selection = selection
        self.presentation = presentation
        self.optionTitle = optionTitle
        self.row = row
    }

    @ContentBuilder public var body: some View {
        switch presentation {
            case .popover(let summary): trigger(summary)
            case .inline: pickerContent
        }
    }

    // --- [TRIGGER]

    private func trigger(_ summary: Summary) -> some View {
        let values = selection.values
        let selected =
            if values.count <= 1 {
                values.compactMap(options.firstIndex(of:)).map { options[$0] }
            } else {
                options.elements.filter(values.contains)
            }
        let value: Text =
            if selected.isEmpty {
                Text("None", bundle: .module)
            } else if case .count = summary {
                Text("Selected: \(selected.count)", bundle: .module)
            } else {
                Text(verbatim: selected.map(optionTitle).formatted(.list(type: .and).locale(locale)))
            }
        let label: Text =
            switch (selected.isEmpty, summary) {
                case (true, _), (_, .chips): title
                case (false, _): value
            }
        return HStack(spacing: 6) {
            Button {
                query = ""
                highlight.option = selected.first
                isPresented = true
            } label: {
                HStack {
                    label.lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                }
            }
            .accessibilityLabel(title)
            .accessibilityValue(value)
            .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { press in
                guard press.modifiers.isDisjoint(with: commandModifiers), let last = selected.last else { return .ignored }
                remove(last)
                return .handled
            }
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                pickerContent
                    .onExitCommand { isPresented = false }
            }

            if case .chips(let maximum) = summary, !selected.isEmpty {
                let visibleCount = min(selected.count, max(0, maximum))
                ForEach(selected.prefix(visibleCount), id: \.self) { option in
                    let name = optionTitle(option)
                    Chip(interaction: .remove(label: Text("Remove \(name)", bundle: .module), action: { remove(option) })) {
                        Text(verbatim: name)
                    }
                }
                if visibleCount < selected.count {
                    Text("+\(selected.count - visibleCount)", bundle: .module)
                        .monospacedDigit()
                        .accessibilityHidden(true)
                }
            }
        }
    }

    // --- [RESULTS]

    private var pickerContent: some View {
        SearchPickerContent(
            title: title,
            results: ranking.results(in: options, matching: query, locale: locale, pinned: pinned, title: optionTitle),
            selection: selection,
            query: $query,
            highlight: highlight,
            optionTitle: optionTitle,
            row: row,
            close: { isPresented = false },
        )
    }

    // --- [SELECTION]

    private func remove(_ option: Option) {
        switch selection {
            case .single(let value):
                if value.wrappedValue == option { value.wrappedValue = nil }
            case .multiple(let values): values.wrappedValue.remove(option)
        }
    }
}

private struct SearchPickerContent<Option: Hashable, Row: View>: View {
    // --- [INPUT]

    let title: Text
    let results: OptionResults<Option>
    let selection: SearchPicker<Option, Row>.Selection
    @Binding var query: String
    let highlight: OptionHighlight<Option>
    let optionTitle: (Option) -> String
    let row: (Option) -> Row
    let close: () -> Void
    @FocusState private var focus: OptionFocus<Option>?

    // --- [PRESENTATION]

    var body: some View {
        let matches = results.identifiers
        let selected = selection.values
        return VStack(alignment: .leading, spacing: 8) {
            TextField(text: $query) { Text(.search) }
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(title)
                .accessibilityAddTraits(.isSearchField)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .writingToolsBehavior(.disabled)
                .focused($focus, equals: .search)
                .onChange(of: query) { _, _ in highlight.option = matches.first }
                .onChange(of: matches) {
                    if highlight.option != nil, highlight.current(in: results) == nil {
                        highlight.option = matches.first
                    }
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    highlight.move(press, in: results, title: optionTitle)
                }
                .onSubmit {
                    if let option = highlight.current(in: results) ?? results.options.first {
                        choose(option)
                    }
                }
                .submitScope()

            if case .multiple(let values) = selection, !matches.isEmpty {
                let allSelected = matches.allSatisfy(selected.contains)
                Button {
                    var current = values.wrappedValue
                    if matches.allSatisfy(current.contains) {
                        current.subtract(matches)
                    } else {
                        current.formUnion(results.options)
                    }
                    values.wrappedValue = current
                } label: {
                    allSelected ? Text("Deselect Results", bundle: .module) : Text("Select Results", bundle: .module)
                }
            }

            OptionRows(
                results: results,
                selected: selected,
                highlight: focus == .search ? highlight : nil,
                focus: $focus,
                row: row,
                pick: choose,
            )

            if !selected.isEmpty {
                Button {
                    switch selection {
                        case .single(let value): value.wrappedValue = nil
                        case .multiple(let values): values.wrappedValue.removeAll()
                    }
                } label: {
                    Text("Clear Selection", bundle: .module)
                }
            }
        }
        .padding()
        .frame(minWidth: 240)
        .defaultFocus($focus, .search)
    }

    // --- [SELECTION]

    private func choose(_ option: Option) {
        switch selection {
            case .single(let value):
                if value.wrappedValue != option { value.wrappedValue = option }
                close()
            case .multiple(let values): values.wrappedValue.formSymmetricDifference([option])
        }
    }
}

public struct ComboBox<Option: Hashable>: View {
    // --- [VALUE]

    public enum Value: ~Sendable {
        case text(Binding<String>)
        case option(Binding<Option?>)
    }

    private let title: Text
    private let options: OrderedSet<Option>
    private let value: Value
    private let optionTitle: (Option) -> String

    @Environment(\.locale) private var locale
    @State private var ranking = OptionRanking<Option>()

    public init(
        _ title: Text,
        options: some Sequence<Option>,
        value: Value,
        optionTitle: @escaping (Option) -> String,
    ) {
        self.title = title
        self.options = OrderedSet(options)
        self.value = value
        self.optionTitle = optionTitle
    }

    @ContentBuilder public var body: some View {
        switch value {
            case .text(let text):
                let suggestions = ranking.results(in: options, matching: text.wrappedValue, locale: locale, title: optionTitle).options
                TextField(text: text) { title }
                    .textInputSuggestions(suggestions, id: \.self) { option in
                        let name = optionTitle(option)
                        Text(verbatim: name).textInputCompletion(name)
                    }
            case .option(let selection):
                RestrictedComboBox(title: title, options: options, selection: selection, optionTitle: optionTitle)
        }
    }
}

private struct RestrictedComboBox<Option: Hashable>: View {
    // --- [INPUT]

    let title: Text
    let options: OrderedSet<Option>
    @Binding var selection: Option?
    let optionTitle: (Option) -> String

    @Environment(\.locale) private var locale
    @State private var edit: RestrictedComboEditor<Option>.Edit?
    @State private var ranking = OptionRanking<Option>()

    // --- [PRESENTATION]

    var body: some View {
        let selected = selection
        let query = edit.flatMap { current in current.base == selected ? current.draft : nil } ?? ""
        RestrictedComboEditor(
            title: title,
            results: ranking.results(in: options, matching: query, locale: locale, title: optionTitle),
            selection: $selection,
            edit: $edit,
            optionTitle: optionTitle,
            locale: locale,
        )
    }
}

private struct RestrictedComboEditor<Option: Hashable>: View {
    // --- [INPUT]

    struct Edit {
        let base: Option?
        var draft: String?
    }

    let title: Text
    let results: OptionResults<Option>
    @Binding var selection: Option?
    @Binding var edit: Edit?
    let optionTitle: (Option) -> String
    let locale: Locale
    @State private var highlight = OptionHighlight<Option>()
    @FocusState private var focus: OptionFocus<Option>?

    // --- [PRESENTATION]

    var body: some View {
        let selected = selection
        let currentEdit = edit.flatMap { current in current.base == selected ? current : nil }
        let options = results.candidates
        let input = Binding(
            get: {
                let selected = selection
                if let edit, edit.base == selected, let draft = edit.draft { return draft }
                let index = selected.flatMap(options.firstIndex(of:))
                return index.map { optionTitle(options[$0]) } ?? ""
            },
            set: { draft in
                let selected = selection
                var current = edit ?? Edit(base: selected)
                guard current.base == selected else { return }
                current.draft = draft
                edit = current
                highlight.option = nil
            },
        )
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                TextField(text: input) { title }
                    .autocorrectionDisabled()
                    .writingToolsBehavior(.disabled)
                    .focused($focus, equals: .search)
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                        let selected = selection
                        if let edit {
                            guard edit.base == selected else { return .ignored }
                            return highlight.move(press, in: results, title: optionTitle)
                        }
                        guard press.key == .downArrow, press.modifiers.isDisjoint(with: commandModifiers) else { return .ignored }
                        guard let option = selected.flatMap(options.firstIndex(of:)).map({ options[$0] }) ?? options.first else { return .ignored }
                        edit = Edit(base: selected)
                        highlight.option = option
                        AccessibilityNotification.Announcement(optionTitle(option)).post()
                        return .handled
                    }
                    .onSubmit { commit(highlight.current(in: results)) }
                    .submitScope()
                Button {
                    focus = .search
                    if edit == nil {
                        edit = Edit(base: selection)
                        highlight.option = nil
                    } else {
                        edit = nil
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .buttonStyle(.borderless)
                .focused($focus, equals: .disclosure)
                .accessibilityLabel(title)
            }

            if currentEdit != nil {
                OptionRows(
                    results: results,
                    selected: selected.map { [$0] } ?? [],
                    highlight: focus == .search ? highlight : nil,
                    focus: $focus,
                    row: { Text(verbatim: optionTitle($0)) },
                    pick: { option in
                        focus = .search
                        commit(option)
                    },
                )
            }
        }
        .onChange(of: focus) { _, current in
            if current == nil { commit(nil) }
        }
        .onChange(of: selected) { _, current in
            if let edit, edit.base != current { self.edit = nil }
        }
        .onKeyPress(.escape, phases: .down) { press in
            guard press.modifiers.isDisjoint(with: commandModifiers) else { return .ignored }
            if edit != nil {
                focus = .search
                edit = nil
            } else if selection != nil {
                selection = nil
            } else {
                return .ignored
            }
            return .handled
        }
    }

    // --- [COMMIT]

    private func commit(_ option: Option?) {
        defer { edit = nil }
        let selected = selection
        guard let edit, edit.base == selected else { return }
        let options = results.candidates
        if let option {
            if option != selected, let index = options.firstIndex(of: option) { selection = options[index] }
            return
        }
        guard let draft = edit.draft else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if selected != nil { selection = nil }
            return
        }
        let matchesTitle: (Option) -> Bool = { option in
            optionTitle(option).compare(text, options: searchComparison, locale: locale) == .orderedSame
        }
        if let selected, let index = options.firstIndex(of: selected), matchesTitle(options[index]) { return }
        var matches = options.lazy.filter(matchesTitle).makeIterator()
        if let match = matches.next(), matches.next() == nil {
            selection = match
        }
    }
}

private struct OptionRows<Option: Hashable, Row: View>: View {
    let results: OptionResults<Option>
    let selected: Set<Option>
    let highlight: OptionHighlight<Option>?
    let focus: FocusState<OptionFocus<Option>?>.Binding
    let row: (Option) -> Row
    let pick: (Option) -> Void

    var body: some View {
        let highlighted = highlight?.current(in: results)
        let options = results.options
        if options.isEmpty {
            Text("No matches", bundle: .module)
                .foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(options, id: \.self) { option in
                            let isSelected = selected.contains(option)
                            Button {
                                pick(option)
                            } label: {
                                HStack {
                                    row(option)
                                    Spacer(minLength: 8)
                                    Image(systemName: "checkmark")
                                        .opacity(isSelected ? 1 : 0)
                                        .accessibilityHidden(true)
                                }
                                .padding(5)
                                .background {
                                    if highlighted == option {
                                        RoundedRectangle(cornerRadius: 4).fill(.selection)
                                    }
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .focused(focus, equals: .option(option))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .id(option)
                        }
                    }
                }
                .frame(maxHeight: 200)
                .onChange(of: highlighted, initial: true) { _, item in
                    if let item { proxy.scrollTo(item) }
                }
            }
        }
    }
}
