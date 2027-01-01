internal import Color
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PickerOption<Content: View>: ~Sendable {
    let text: SearchableCandidate
    let icon: SymbolSource?
    private(set) var isDisabled: Bool
    private(set) var explain: (@MainActor () -> Void)?
    private let content: (PickerOptionLabel) -> Content

    public init(
        _ title: String, subtitle: String? = nil, keywords: [String] = [], icon: SymbolSource? = nil, isDisabled: Bool = false,
        @ContentBuilder content: @escaping (_ label: PickerOptionLabel) -> Content = { label in label }
    ) {
        text = SearchableCandidate(title: title, keywords: keywords, subtitle: subtitle)
        (self.icon, self.isDisabled, self.content) = (icon, isDisabled, content)
    }

    var isOffered: Bool { !isDisabled && explain == nil }
    var isLocked: Bool { !isDisabled && explain != nil }
    @MainActor var view: Content { content(PickerOptionLabel(title: text.title, subtitle: text.subtitle, icon: icon)) }

    public func unavailableOption(_ explain: @escaping @MainActor () -> Void) -> Self {
        var locked = self
        locked.explain = explain
        return locked
    }

    func inheriting(_ parent: Self?) -> Self {
        var option = self
        option.isDisabled = isDisabled || parent?.isDisabled == true
        option.explain = explain ?? parent?.explain
        return option
    }

    @MainActor func activate(_ choose: () -> Void) {
        switch (isDisabled, explain) {
        case (true, _): break
        case (false, let explain?): explain()
        case (false, nil): choose()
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

@MainActor struct OptionSelection<ID: Hashable> {
    let isRequired: Bool
    private let binding: Binding<Set<ID>>
    private let limit: Int?

    init(_ id: Binding<ID>) { (binding, isRequired, limit) = (id.onlyMember, true, nil) }
    init(_ id: Binding<ID?>) { (binding, isRequired, limit) = (id.members, false, nil) }
    init(_ ids: Binding<Set<ID>>, limit: Int?) { (binding, isRequired, self.limit) = (ids, false, max(0, limit ?? .max)) }

    var allowsSeveral: Bool { limit != nil }
    var ids: Set<ID> { binding.wrappedValue }

    var canSelect: (ID) -> Bool {
        let selected = ids
        let hasRoom = limit.map { selected.count < $0 } ?? true
        return { hasRoom || selected.contains($0) }
    }

    func toggle(_ id: ID?) { id.map { select(toggling($0)) } }
    func choose(_ id: ID?) { id.map { select(allowsSeveral ? toggling($0) : [$0]) } }
    func select(_ ids: Set<ID>) { binding.commit(ids) }

    func bulk(over options: @autoclosure () -> [ID]) -> (selects: Bool, ids: Set<ID>)? {
        limit.flatMap { limit in
            let (offered, selected) = (options(), ids)
            let missing = offered.lazy.filter { !selected.contains($0) }
            return switch (offered.isEmpty, missing.isEmpty) {
            case (true, _): nil
            case (false, true): (false, selected.subtracting(offered))
            case (false, false): (true, selected.union(missing.prefix(max(0, limit - selected.count))))
            }
        }
    }

    private func toggling(_ id: ID) -> Set<ID> {
        let selected = ids
        return switch limit {
        case _ where !isRequired && selected.contains(id): selected.subtracting([id])
        case nil: [id]
        case let maximum? where selected.count < maximum: selected.union([id])
        case .some: selected
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Hashable {
    fileprivate var onlyMember: Set<Self> {
        get { [self] }
        set { self = newValue.first ?? self }
    }
}

extension Optional where Wrapped: Hashable {
    fileprivate var members: Set<Wrapped> {
        get { map { Set([$0]) } ?? [] }
        set { self = newValue.first }
    }
}
