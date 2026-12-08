internal import Algorithms
public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FilterQuery<FieldID: Hashable, OptionID: Hashable> {
    public enum Combination: String, Codable, Sendable {
        case all
        case any
    }

    public enum Value: ~Sendable {
        case options(Set<OptionID>)
        case text([String])
    }

    public var combination: Combination
    public var conditions: [FilterCondition<FieldID, OptionID>]

    public init(combination: Combination = .all, conditions: [FilterCondition<FieldID, OptionID>] = []) {
        self.combination = combination
        self.conditions = conditions
    }

    public func matches(locale: Locale, value: (FieldID) -> Value?) -> Bool {
        let matchAll = combination == .all
        var matched = true
        for condition in conditions where condition.predicate.isActive {
            matched = condition.predicate.matches(value(condition.field), locale: locale)
            if matched != matchAll { return matched }
        }
        return matched
    }
}

extension FilterQuery: Sendable where FieldID: Sendable, OptionID: Sendable {}
extension FilterQuery: Codable where FieldID: Codable, OptionID: Codable {}

public struct FilterCondition<FieldID: Hashable, OptionID: Hashable>: Identifiable, Hashable {
    public enum OptionComparison: String, CaseIterable, Codable, Sendable {
        case includesAny
        case excludesAll

        fileprivate var title: Text {
            switch self {
                case .includesAny: Text("Is any of", bundle: .module)
                case .excludesAll: Text("Is none of", bundle: .module)
            }
        }
    }

    public enum TextComparison: String, CaseIterable, Codable, Sendable {
        case contains
        case doesNotContain

        fileprivate var title: Text {
            switch self {
                case .contains: Text("Contains", bundle: .module)
                case .doesNotContain: Text("Does not contain", bundle: .module)
            }
        }
    }

    public enum Predicate: Hashable {
        case options(OptionComparison, Set<OptionID>)
        case text(TextComparison, String)

        fileprivate var isActive: Bool {
            switch self {
                case .options(_, let values): !values.isEmpty
                case .text(_, let text): !text.isEmpty
            }
        }

        fileprivate var includesOptions: Bool {
            optionSelection?.comparison == .includesAny
        }

        fileprivate var optionSelection: (comparison: OptionComparison, value: Set<OptionID>)? {
            if case .options(let comparison, let value) = self { (comparison, value) } else { nil }
        }

        fileprivate var textSelection: (comparison: TextComparison, value: String)? {
            if case .text(let comparison, let value) = self { (comparison, value) } else { nil }
        }

        fileprivate func matches(_ value: FilterQuery<FieldID, OptionID>.Value?, locale: Locale) -> Bool {
            switch (self, value) {
                case (.options(let comparison, let sought), .options(let available)):
                    return sought.isDisjoint(with: available) == (comparison == .excludesAll)
                case (.text(let comparison, let needle), .text(let available)):
                    let found = available.contains { text in
                        text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil
                    }
                    return found == (comparison == .contains)
                case (.options(.excludesAll, _), nil), (.text(.doesNotContain, _), nil):
                    return true
                default:
                    return false
            }
        }
    }

    public let id: UUID
    public let field: FieldID
    public var predicate: Predicate
    public var isLocked: Bool

    public init(field: FieldID, predicate: Predicate, id: UUID = UUID(), isLocked: Bool = false) {
        self.id = id
        self.field = field
        self.predicate = predicate
        self.isLocked = isLocked
    }
}

extension FilterCondition: Sendable where FieldID: Sendable, OptionID: Sendable {}
extension FilterCondition: Codable where FieldID: Codable, OptionID: Codable {}
extension FilterCondition.Predicate: Sendable where OptionID: Sendable {}
extension FilterCondition.Predicate: Codable where OptionID: Codable {}

public struct FilterField<FieldID: Hashable, OptionID: Hashable>: Identifiable, ~Sendable {
    public struct Option: Identifiable, ~Sendable {
        public let id: OptionID
        public let title: String
        public let systemImage: String?

        public init(id: OptionID, title: String, systemImage: String? = nil) {
            self.id = id
            self.title = title
            self.systemImage = systemImage
        }
    }

    public enum Kind: ~Sendable {
        case options([Option])
        case text
    }

    public let id: FieldID
    public let title: String
    public let kind: Kind

    public init(id: FieldID, title: String, kind: Kind) {
        self.id = id
        self.title = title
        self.kind = kind
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FilterBar<FieldID: Hashable, OptionID: Hashable>: View {
    // --- [CONFIGURATION]

    private typealias Field = FilterField<FieldID, OptionID>
    private typealias Options = OrderedDictionary<OptionID, Field.Option>
    private typealias Condition = FilterCondition<FieldID, OptionID>
    private typealias Predicate = Condition.Predicate

    @Binding private var query: FilterQuery<FieldID, OptionID>
    private let fields: OrderedDictionary<FieldID, (title: String, options: Options?)>

    @Environment(\.locale) private var locale
    @State private var edit: Edit?
    @State private var focusReturn: (presentationID: UUID, anchor: Anchor)?
    @FocusState private var focusedAnchor: Anchor?

    public init(query: Binding<FilterQuery<FieldID, OptionID>>, fields: [FilterField<FieldID, OptionID>]) {
        _query = query
        self.fields = fields.reduce(into: [:]) { catalog, field in
            guard catalog[field.id] == nil else { return }
            let options: Options? =
                switch field.kind {
                    case .options(let options): Options(options.lazy.map { option in (option.id, option) }, uniquingKeysWith: { first, _ in first })
                    case .text: nil
                }
            catalog[field.id] = (field.title, options)
        }
    }

    // --- [CONDITIONS]

    private struct ConditionRow: Identifiable {
        struct ID: Hashable {
            let conditionID: UUID
            let occurrence: Int
        }

        let id: ID
        let revisions: [Condition]

        var condition: Condition { revisions[id.occurrence] }

        func index(in conditions: [Condition]) -> Int? {
            var occurrence = 0
            var target: Int?
            for (index, condition) in conditions.enumerated() where condition.id == id.conditionID {
                guard revisions.indices.contains(occurrence), revisions[occurrence] == condition else { return nil }
                if occurrence == id.occurrence { target = index }
                occurrence += 1
            }
            return occurrence == revisions.count ? target : nil
        }
    }

    private func conditionRows(in conditions: [Condition]) -> [ConditionRow] {
        let groups = Dictionary(grouping: conditions, by: \.id)
        var occurrences: [UUID: Int] = [:]
        return conditions.map { condition in
            let occurrence = occurrences[condition.id, default: 0]
            occurrences[condition.id] = occurrence + 1
            return ConditionRow(
                id: .init(conditionID: condition.id, occurrence: occurrence),
                revisions: groups[condition.id, default: []],
            )
        }
    }

    private func allowsInclusion(for field: FieldID, in conditions: [Condition], replacing original: Condition? = nil) -> Bool {
        if original?.predicate.includesOptions == true { return true }
        return !conditions.contains { condition in
            condition.field == field && condition.predicate.includesOptions
        }
    }

    // --- [EDIT]

    private enum Anchor: Hashable {
        case add
        case chip(ConditionRow.ID)
    }

    private struct Presentation: Identifiable {
        let id: UUID
    }

    private struct Edit {
        let id = UUID()
        var draft: Draft?

        var anchor: Anchor {
            if case .existing(let row)? = draft?.source { .chip(row.id) } else { .add }
        }
    }

    private struct Draft {
        enum Source {
            case new(FieldID)
            case existing(ConditionRow)
        }

        let source: Source
        var predicate: Predicate

        var field: FieldID {
            switch source {
                case .new(let field): field
                case .existing(let row): row.condition.field
            }
        }

        var original: Condition? {
            if case .existing(let row) = source { row.condition } else { nil }
        }
    }

    // --- [BAR]

    public var body: some View {
        let conditions = query.conditions
        let activeCount = conditions.count(where: \.predicate.isActive)
        FlowLayout {
            Picker(LocalizedStringResource("Match", locale: locale, bundle: .module), selection: $query.combination) {
                Text("Match All", bundle: .module).tag(FilterQuery<FieldID, OptionID>.Combination.all)
                Text("Match Any", bundle: .module).tag(FilterQuery<FieldID, OptionID>.Combination.any)
            }
            .labelsHidden()
            .fixedSize()

            ForEach(conditionRows(in: conditions)) { row in chip(row) }

            Button {
                edit = Edit()
            } label: {
                Label {
                    activeCount > 0 ? Text("Add Filter (\(activeCount))", bundle: .module) : Text("Add Filter", bundle: .module)
                } icon: {
                    Image(systemName: "line.3.horizontal.decrease")
                }
            }
            .disabled(fields.isEmpty)
            .focused($focusedAnchor, equals: .add)
            .popover(item: presented(at: .add)) { popover($0) }

            if conditions.contains(where: { condition in !condition.isLocked }) {
                Button(LocalizedStringResource("Clear Filters", locale: locale, bundle: .module)) {
                    var current = query
                    let count = current.conditions.count
                    current.conditions.removeAll { condition in !condition.isLocked }
                    if current.conditions.count != count { query = current }
                }
            }
        }
    }

    private func chip(_ row: ConditionRow) -> some View {
        let condition = row.condition
        let field = fields[condition.field]
        let title = field?.title ?? String(describing: condition.field)
        let anchor = Anchor.chip(row.id)
        let remove = ChipInteraction.remove(
            label: Text("Remove \(title) filter", bundle: .module),
            action: {
                var current = query
                if let index = row.index(in: current.conditions) {
                    current.conditions.remove(at: index)
                    query = current
                }
            },
        )
        return Chip(interaction: condition.isLocked ? .display : remove) {
            Button {
                edit = Edit(draft: Draft(source: .existing(row), predicate: condition.predicate))
            } label: {
                let label = summary(of: condition.predicate, title: title, options: field?.options ?? [:])
                if condition.isLocked {
                    Label {
                        label
                    } icon: {
                        Image(systemName: "lock")
                    }
                } else {
                    label
                }
            }
            .buttonStyle(.plain)
            .focusable(interactions: .activate)
            .focused($focusedAnchor, equals: anchor)
            .popover(item: presented(at: anchor)) { popover($0) }
        }
    }

    private func summary(of predicate: Predicate, title: String, options: Options) -> Text {
        let comparisonTitle: Text
        let value: String
        switch predicate {
            case .text(let comparison, let text):
                comparisonTitle = comparison.title
                value = text
            case .options(let comparison, let values):
                let labels: [(position: Int, title: String)] = values.map { id in
                    if let position = options.index(forKey: id) { return (position, options.values[position].title) }
                    return (options.count, String(describing: id))
                }
                comparisonTitle = comparison.title
                value = labels.sorted(by: <).map(\.title).formatted(.list(type: .and).locale(locale))
        }
        return Text("\(Text(verbatim: title)) \(comparisonTitle) \(Text(verbatim: value))", bundle: .module)
    }

    // --- [POPOVER]

    private func presented(at anchor: Anchor) -> Binding<Presentation?> {
        let ownerID = edit?.anchor == anchor ? edit?.id : nil
        return Binding(
            get: {
                guard let edit, edit.anchor == anchor else { return nil }
                return Presentation(id: edit.id)
            },
            set: { presentation in
                if presentation == nil, let ownerID, edit?.id == ownerID { edit = nil }
            },
        )
    }

    private func popover(_ presentation: Presentation) -> some View {
        VStack(spacing: 0) {
            if let edit, edit.id == presentation.id {
                if let draft = edit.draft {
                    editor(draft, in: presentation)
                } else {
                    chooseField(in: presentation)
                }
            }
        }
        .onExitCommand { finish(presentation) }
        .onDisappear {
            if edit?.id == presentation.id { edit = nil }
            guard let requested = focusReturn, requested.presentationID == presentation.id else { return }
            focusReturn = nil
            guard edit == nil else { return }
            if case .chip(let id) = requested.anchor, query.conditions.count(where: { condition in condition.id == id.conditionID }) > id.occurrence {
                focusedAnchor = requested.anchor
            } else if !fields.isEmpty {
                focusedAnchor = .add
            }
        }
    }

    private func chooseField(in presentation: Presentation) -> some View {
        let title: (FieldID) -> String = { fields[$0]?.title ?? String(describing: $0) }
        return SearchPicker(
            Text("Field", bundle: .module),
            options: fields.keys,
            selection: .single(
                Binding(
                    get: { nil },
                    set: { id in
                        guard edit?.id == presentation.id, edit?.draft == nil, let id, let field = fields[id] else { return }
                        let predicate: Predicate =
                            if field.options == nil {
                                .text(.contains, "")
                            } else {
                                .options(allowsInclusion(for: id, in: query.conditions) ? .includesAny : .excludesAll, [])
                            }
                        edit?.draft = Draft(source: .new(id), predicate: predicate)
                    },
                )
            ),
            presentation: .inline,
            optionTitle: title,
            row: { Text(verbatim: title($0)) },
        )
    }

    // --- [EDITOR]

    private func editor(_ draft: Draft, in presentation: Presentation) -> some View {
        let predicate = Binding(
            get: { edit?.id == presentation.id ? edit?.draft?.predicate ?? draft.predicate : draft.predicate },
            set: { next in
                if edit?.id == presentation.id { edit?.draft?.predicate = next }
            },
        )
        let field = fields[draft.field]
        let original = draft.original
        let conditions = query.conditions
        let canInclude = draft.predicate.optionSelection != nil && allowsInclusion(for: draft.field, in: conditions, replacing: original)
        let plan = commit(for: draft, in: conditions, allowsInclusion: canInclude)
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: field?.title ?? String(describing: draft.field))
                .font(.headline)
            predicateEditor(predicate, options: field?.options ?? [:], original: original, allowsInclusion: canInclude)
            if case .blocked(let message?) = plan {
                message.foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(LocalizedStringResource("Cancel", locale: locale, bundle: .module), role: .cancel) {
                    finish(presentation)
                }
                Button(LocalizedStringResource("Apply", locale: locale, bundle: .module)) {
                    apply(presentation)
                }
                .disabled(!plan.isReady)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 240)
    }

    @ViewBuilder
    private func predicateEditor(
        _ predicate: Binding<Predicate>,
        options: Options,
        original: Condition?,
        allowsInclusion: Bool,
    ) -> some View {
        let isLocked = original?.isLocked == true
        let comparisonTitle = LocalizedStringResource("Comparison", locale: locale, bundle: .module)
        switch predicate.wrappedValue {
            case .options(let comparison, let selected):
                let selection = selectionBinding(
                    predicate,
                    initial: (comparison, selected),
                    at: \.optionSelection,
                    make: Predicate.options,
                    isLocked: isLocked,
                )
                let pinned = original?.predicate.optionSelection?.value ?? []
                let title: (OptionID) -> String = { options[$0]?.title ?? String(describing: $0) }
                let retired =
                    chain(pinned, selected.lazy.filter { !pinned.contains($0) }).lazy.filter { options[$0] == nil }
                    .map { (id: $0, title: String(describing: $0)) }
                    .sorted(using: KeyPathComparator(\.title))
                let comparisons = Condition.OptionComparison.allCases.filter { candidate in
                    candidate != .includesAny || allowsInclusion || candidate == comparison
                }
                Picker(comparisonTitle, selection: selection.comparison) {
                    ForEach(comparisons, id: \.self) { comparison in
                        comparison.title.tag(comparison)
                    }
                }
                .disabled(isLocked)
                SearchPicker(
                    Text("Values", bundle: .module),
                    options: chain(options.keys, retired.lazy.map(\.id)),
                    pinned: pinned,
                    selection: .multiple(selection.value),
                    presentation: .inline,
                    optionTitle: title,
                    row: { id in
                        if let image = options[id]?.systemImage {
                            Label(title(id), systemImage: image)
                        } else {
                            Text(verbatim: title(id))
                        }
                    },
                )

            case .text(let comparison, let text):
                let selection = selectionBinding(
                    predicate,
                    initial: (comparison, text),
                    at: \.textSelection,
                    make: Predicate.text,
                    isLocked: isLocked,
                )
                Picker(comparisonTitle, selection: selection.comparison) {
                    ForEach(Condition.TextComparison.allCases, id: \.self) { comparison in comparison.title.tag(comparison) }
                }
                .disabled(isLocked)
                TextField(text: selection.value) {
                    Text("Value", bundle: .module)
                }
        }
    }

    private func selectionBinding<Comparison, Value>(
        _ predicate: Binding<Predicate>,
        initial: (comparison: Comparison, value: Value),
        at keyPath: KeyPath<Predicate, (comparison: Comparison, value: Value)?>,
        make: @escaping (Comparison, Value) -> Predicate,
        isLocked: Bool,
    ) -> Binding<(comparison: Comparison, value: Value)> {
        Binding(
            get: { predicate.wrappedValue[keyPath: keyPath] ?? initial },
            set: { next in
                if let current = predicate.wrappedValue[keyPath: keyPath] {
                    predicate.wrappedValue = make(isLocked ? current.comparison : next.comparison, next.value)
                }
            },
        )
    }

    // --- [COMMIT]

    private enum Commit {
        case append
        case replace(Int)
        case remove(Int)
        case unchanged
        case blocked(Text?)

        var isReady: Bool {
            if case .blocked = self { false } else { true }
        }
    }

    private func apply(_ presentation: Presentation) {
        guard let edit, edit.id == presentation.id, let draft = edit.draft else { return }
        var current = query
        let plan = commit(
            for: draft,
            in: current.conditions,
            allowsInclusion: allowsInclusion(for: draft.field, in: current.conditions, replacing: draft.original),
        )
        var destination: Anchor?
        switch plan {
            case .append: current.conditions.append(Condition(field: draft.field, predicate: draft.predicate))
            case .replace(let index): current.conditions[index].predicate = draft.predicate
            case .remove(let index):
                current.conditions.remove(at: index)
                destination = .add
            case .unchanged:
                finish(presentation)
                return
            case .blocked: return
        }
        finish(presentation, returningTo: destination)
        query = current
    }

    private func commit(for draft: Draft, in conditions: [Condition], allowsInclusion: @autoclosure () -> Bool) -> Commit {
        let field = fields[draft.field]
        let original = draft.original?.predicate
        let change: Commit
        switch draft.source {
            case .new:
                guard draft.predicate.isActive else { return .blocked(nil) }
                change = .append
            case .existing(let row):
                guard let index = row.index(in: conditions) else { return .blocked(Text("This filter changed. Reopen it to continue editing.", bundle: .module)) }
                if !row.condition.isLocked, !draft.predicate.isActive { return .remove(index) }
                if row.condition.predicate == draft.predicate { return .unchanged }
                change = .replace(index)
        }
        switch (field?.options, draft.predicate) {
            case (nil, .text) where field != nil || original?.textSelection != nil:
                return change
            case (let options, .options(let comparison, let selected)) where options != nil || (field == nil && original?.optionSelection != nil):
                if comparison == .includesAny, !allowsInclusion() { return .blocked(Text("This field already has an inclusion filter.", bundle: .module)) }
                let committed = original?.optionSelection?.value ?? []
                if !selected.allSatisfy({ options?[$0] != nil || committed.contains($0) }) { return .blocked(Text("Deselect the values that are no longer available.", bundle: .module)) }
                return change
            default:
                return .blocked(Text("This field is no longer available for this filter.", bundle: .module))
        }
    }

    private func finish(_ presentation: Presentation, returningTo anchor: Anchor? = nil) {
        guard let edit, edit.id == presentation.id else { return }
        focusReturn = (presentation.id, anchor ?? edit.anchor)
        self.edit = nil
    }
}
