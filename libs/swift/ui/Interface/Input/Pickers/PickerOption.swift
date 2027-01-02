internal import Algorithms
internal import CasePaths
internal import Color
public import Foundation
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable private enum OptionAvailability {
    case offered
    case locked(@MainActor () -> Void)
    case disabled
}

public struct PickerOption<Content: View>: ~Sendable {
    let text: SearchableCandidate
    let icon: SymbolSource?
    private var availability: OptionAvailability
    private let content: (PickerOptionLabel) -> Content

    public init(
        _ title: String, subtitle: String? = nil, keywords: [String] = [], icon: SymbolSource? = nil, isDisabled: Bool = false, explain: (@MainActor () -> Void)? = nil,
        @ContentBuilder content: @escaping (_ label: PickerOptionLabel) -> Content = { label in label }
    ) {
        text = SearchableCandidate(title: title, keywords: keywords, subtitle: subtitle)
        (self.icon, self.content) = (icon, content)
        availability = isDisabled ? .disabled : explain.map(OptionAvailability.locked) ?? .offered
    }

    var isOffered: Bool { availability.is(\.offered) }
    var isLocked: Bool { availability.is(\.locked) }
    var isDisabled: Bool { availability.is(\.disabled) }
    @MainActor var view: Content { content(PickerOptionLabel(title: text.title, subtitle: text.subtitle, icon: icon)) }

    func inheriting(_ parent: Self?) -> Self {
        var option = self
        option.availability =
            switch (availability, parent?.availability) {
            case (.disabled, _), (_, .disabled): .disabled
            case (.locked, _): availability
            case (.offered, let inherited): inherited ?? .offered
            }
        return option
    }

    @MainActor func activate(when isActive: Bool = true, _ choose: @MainActor () -> Void) {
        switch (isActive, availability) {
        case (true, .offered): choose()
        case (true, .locked(let explain)): explain()
        case (false, _), (_, .disabled): return
        }
    }
}

public struct PickerOptionLabel: View {
    let title: String
    let subtitle: String?
    let icon: SymbolSource?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            Text(verbatim: title).helpWhenTruncated(Text(verbatim: title))
            subtitle.map { Text(verbatim: $0).helpWhenTruncated(Text(verbatim: $0)).font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .secondary : .disabled)) }
        }.labeled(with: icon)
    }
}

@MainActor public struct OptionSelection<ID: Hashable> {
    private enum Mode {
        case required(Binding<ID>)
        case optional(Binding<ID?>)
        case multiple(Binding<Set<ID>>, limit: Int)
        case command(@MainActor (ID) -> Void, clear: (@MainActor () -> Void)?)
    }

    private let mode: Mode
    var didChoose: (@MainActor () -> Void)?

    public init(_ id: Binding<ID>) { mode = .required(id) }
    public init(_ id: Binding<ID?>) { mode = .optional(id) }
    public init(_ ids: Binding<Set<ID>>, limit: Int? = nil) { mode = .multiple(ids, limit: max(0, limit ?? .max)) }
    public init(onSelect: @escaping @MainActor (ID) -> Void, onClear: (@MainActor () -> Void)? = nil) { mode = .command(onSelect, clear: onClear) }

    private var policy: (ids: Set<ID>, required: Bool, limit: Int?) {
        switch mode {
        case .required(let id): ([id.wrappedValue], true, nil)
        case .optional(let id): (id.wrappedValue.map { [$0] } ?? [], false, nil)
        case .multiple(let ids, let limit): (ids.wrappedValue, false, limit)
        case .command(_, let clear): ([], clear == nil, nil)
        }
    }

    var isRequired: Bool { policy.required }
    var allowsSeveral: Bool { policy.limit != nil }
    var ids: Set<ID> { policy.ids }

    var canSelect: (ID) -> Bool {
        let (selected, _, limit) = policy
        return selected.count < (limit ?? .max) ? { _ in true } : selected.contains
    }

    @discardableResult func toggle(_ id: ID?) -> Bool { choose(id, toggling: true) }

    @discardableResult func choose(_ id: ID?, toggling: Bool = false) -> Bool {
        let (selected, required, limit) = policy
        return select(
            id.map { id in
                switch limit {
                case .some: selected.symmetricDifference([id])
                case nil: toggling && !required && selected.contains(id) ? [] : [id]
                }
            })
    }

    @discardableResult func select(_ proposed: Set<ID>?) -> Bool {
        switch (mode, proposed, proposed?.first) {
        case (.required(let binding), let ids?, let id?) where ids.count == 1: binding.commit(id)
        case (.optional(let binding), let ids?, let id) where ids.count <= 1: binding.commit(id)
        case (.multiple(let binding, let limit), let ids?, _) where ids.count <= limit || ids.isSubset(of: binding.wrappedValue): binding.commit(ids)
        case (.command(let run, _), let ids?, let id?) where ids.count == 1: run(id)
        case (.command(_, let clear?), .some, nil): clear()
        default: return false
        }
        didChoose?()
        return true
    }

    func bulk(over options: @autoclosure () -> [ID]) -> (selects: Bool, ids: Set<ID>)? {
        policy.limit.flatMap { limit in
            let (offered, selected) = (options(), ids)
            let missing = offered.lazy.filter { !selected.contains($0) }
            return switch (offered.isEmpty, missing.isEmpty) {
            case (true, _): nil
            case (false, true): (false, selected.subtracting(offered))
            case (false, false): (true, selected.union(missing.prefix(max(0, limit - selected.count))))
            }
        }
    }
}

public struct InheritedPicker<Value: Hashable>: View {
    private let title: LocalizedStringResource

    @Binding private var selection: Value?

    private let inherited: Value?
    private let values: [Value]
    private let label: (Value) -> Text

    public init(_ title: LocalizedStringResource, selection: Binding<Value?>, inherited: Value? = nil, values: [Value], label: @escaping (Value) -> Text) {
        (self.title, _selection, self.inherited, self.values, self.label) = (title, selection, inherited, Array(values.uniqued()), label)
    }

    public var body: some View {
        Picker(title, selection: $selection) {
            (inherited.map { value in Text("Inherit (\(label(value)))", bundle: .module) } ?? Text(.inherit)).tag(Value?.none)
            selection.flatMap { current in values.contains(current) ? nil : label(current).tag(current).disabled(true).accessibilityValue(Text(.unavailable)) }
            ForEach(values, id: \.self, content: label)
        }
    }
}

public struct PopUpPicker<ID: Hashable, Options: View, Face: View>: View {
    private let title: LocalizedStringResource

    @Binding private var selection: ID

    private let options: Options
    private let label: Face

    @FocusState private var isFocused: Bool

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, @ContentBuilder options: () -> Options, @ContentBuilder label: () -> Face) {
        (self.title, _selection, self.options, self.label) = (title, selection, options(), label())
    }

    public var body: some View {
        let picker = Picker(title, selection: $selection) { options }
        Menu {
            picker.pickerStyle(.inline).labelsHidden()
        } label: {
            label.contentShape(.rect)
        }.menuStyle(.accessory(face: .plain, title: .automatic, order: .fixed, fitting: [])).focused($isFocused).focusVisibleRing(isFocused: isFocused).accessibilityRepresentation {
            picker.pickerStyle(.menu)
        }
    }
}
