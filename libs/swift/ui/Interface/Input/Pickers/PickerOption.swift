internal import Color
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PickerOption<Content: View>: ~Sendable {
    let text: SearchableCandidate
    let icon: SymbolSource?
    let isDisabled: Bool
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

    public func unavailableOption(_ explain: @escaping @MainActor () -> Void) -> Self {
        var locked = self
        locked.explain = explain
        return locked
    }

    @MainActor var view: Content { content(PickerOptionLabel(title: text.title, subtitle: text.subtitle, icon: icon)) }
}

public struct PickerOptionLabel: View {
    let title: String
    let subtitle: String?
    let icon: SymbolSource?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    public var body: some View {
        let text = VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            Text(verbatim: title).helpWhenTruncated(Text(verbatim: title))
            subtitle.map { Text(verbatim: $0).helpWhenTruncated(Text(verbatim: $0)).font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .secondary : .disabled)) }
        }
        switch icon {
        case let icon?:
            Label {
                text
            } icon: {
                Glyph(icon)
            }
        case nil: text
        }
    }
}

@MainActor struct OptionSelection<ID: Hashable> {
    let isRequired: Bool
    let allowsSeveral: Bool
    private let binding: Binding<Set<ID>>
    private let limit: Int

    init(_ id: Binding<ID>) { (binding, isRequired, allowsSeveral, limit) = (id.onlyMember, true, false, .max) }

    init(_ id: Binding<ID?>) { (binding, isRequired, allowsSeveral, limit) = (id.members, false, false, .max) }

    init(_ ids: Binding<Set<ID>>, limit: Int?) { (binding, isRequired, allowsSeveral, self.limit) = (ids, false, true, limit ?? .max) }

    var ids: Set<ID> { binding.wrappedValue }

    func canSelect(_ id: ID) -> Bool { ids.contains(id) || ids.count < limit }

    func toggle(_ id: ID?) { select(id.map { toggling($0) } ?? ids) }

    func choose(_ id: ID?) { select(id.map { allowsSeveral ? toggling($0) : [$0] } ?? ids) }

    func select(_ ids: Set<ID>) { binding.commit(ids) }

    func bulk(over offered: [ID]) -> (selects: Bool, ids: Set<ID>)? {
        let missing = offered.filter { !ids.contains($0) }
        let result = missing.isEmpty ? ids.subtracting(offered) : ids.union(missing.prefix(max(0, limit - ids.count)))
        return allowsSeveral && !offered.isEmpty ? (!missing.isEmpty, result) : nil
    }

    private func toggling(_ id: ID) -> Set<ID> {
        switch (ids.contains(id), allowsSeveral) {
        case (true, _): ids.subtracting([id])
        case (false, false): [id]
        case (false, true): canSelect(id) ? ids.union([id]) : ids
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
