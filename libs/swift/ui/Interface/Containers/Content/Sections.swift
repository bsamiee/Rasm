public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public enum DisclosureExpansion<ID: Hashable & Sendable>: Sendable {
    case exclusive(ID?)
    case multiple(Set<ID>)

    @MainActor
    public static func isExpanded(_ id: ID, in expansion: Binding<Self>) -> Binding<Bool> {
        Binding(
            get: {
                switch expansion.wrappedValue {
                    case .exclusive(let expanded): expanded == id
                    case .multiple(let expanded): expanded.contains(id)
                }
            },
            set: { isExpanded, transaction in
                let selection: Self
                switch expansion.wrappedValue {
                    case .exclusive(let expanded):
                        let wasExpanded = expanded == id
                        guard isExpanded != wasExpanded else { return }
                        selection = .exclusive(isExpanded ? id : nil)
                    case .multiple(var expanded):
                        let changed = isExpanded ? expanded.insert(id).inserted : expanded.remove(id) != nil
                        guard changed else { return }
                        selection = .multiple(expanded)
                }
                expansion.transaction(transaction).wrappedValue = selection
            },
        )
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle, Sendable {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack {
                    configuration.label
                    Spacer(minLength: 0)
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                let isExpanded = press.key == .rightArrow
                guard press.modifiers.isDisjoint(with: [.shift, .control, .option, .command]), configuration.isExpanded != isExpanded else { return .ignored }
                configuration.isExpanded = isExpanded
                return .handled
            }
            .accessibilityRepresentation {
                DisclosureGroup(isExpanded: configuration.$isExpanded) {
                    EmptyView()
                } label: {
                    configuration.label
                }
                .disclosureGroupStyle(.automatic)
            }

            if configuration.isExpanded {
                configuration.content
            }
        }
        .motionAnimation(.default, value: configuration.isExpanded)
    }
}

public struct DividedStack<Content: View>: View {
    private let content: Content
    @Environment(\.interfaceTheme) private var theme

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        Group(subviews: content) { rows in
            VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id {
                        Divider().accessibilityHidden(true)
                    }
                    row
                }
            }
        }
    }
}
