public import CoreFoundation
import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct WelcomeContent<Recent: Identifiable, Mark: View, Title: View, Tagline: View, Actions: View, Row: View>: View {
    // --- [CONTENT]

    private let recents: OrderedDictionary<Recent.ID, Recent>
    private let sidebarThreshold: CGFloat
    private let recentLabel: Text
    private let mark: Mark
    private let title: Title
    private let tagline: Tagline
    private let actions: Actions
    private let row: (Recent) -> Row
    private let onOpen: (Recent) -> Void
    private let isPrimaryActionHovered: Bool

    @Binding private var selection: Recent.ID?
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var introductionHeight: CGFloat?

    public init(
        recents: [Recent],
        selection: Binding<Recent.ID?>,
        sidebarThreshold: CGFloat,
        recentLabel: Text,
        isPrimaryActionHovered: Bool = false,
        onOpen: @escaping (Recent) -> Void,
        @ViewBuilder mark: () -> Mark = { EmptyView() },
        @ViewBuilder title: () -> Title,
        @ViewBuilder tagline: () -> Tagline = { EmptyView() },
        @ViewBuilder actions: () -> Actions = { EmptyView() },
        @ViewBuilder row: @escaping (Recent) -> Row,
    ) {
        self.recents = OrderedDictionary(recents.lazy.map { item in (item.id, item) }, uniquingKeysWith: { first, _ in first })
        _selection = selection
        self.sidebarThreshold = max(0, sidebarThreshold.isFinite ? sidebarThreshold : 0)
        self.recentLabel = recentLabel
        self.isPrimaryActionHovered = isPrimaryActionHovered
        self.mark = mark()
        self.title = title()
        self.tagline = tagline()
        self.actions = actions()
        self.row = row
        self.onOpen = onOpen
    }

    public var body: some View {
        GeometryReader { geometry in
            let spacing = theme.metrics.itemSpacing
            let wide = geometry.size.width >= sidebarThreshold
            let measuresIntroduction = !wide && !recents.isEmpty
            let layout = wide ? AnyLayout(HStackLayout(spacing: spacing)) : AnyLayout(VStackLayout(spacing: spacing))
            let availableHeight: CGFloat = geometry.size.height - (spacing ?? 0)
            let compactLimit: CGFloat = max(0, availableHeight) / 2
            let viewportHeight: CGFloat? = measuresIntroduction ? min(introductionHeight ?? compactLimit, compactLimit) : nil
            layout {
                ScrollView {
                    introduction
                        .frame(maxWidth: .infinity)
                        .padding(.all, theme.metrics.contentPadding)
                        .onGeometryChange(for: CGFloat?.self) { geometry in
                            measuresIntroduction ? geometry.size.height : nil
                        } action: { height in
                            introductionHeight = height
                        }
                }
                .frame(height: viewportHeight)
                .modifier(Starfield(isSurging: isPrimaryActionHovered))
                if !recents.isEmpty {
                    recentItems
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .onChange(of: missingSelection, initial: true) { _, missing in
            if let missing, selection == missing { selection = nil }
        }
    }

    private var introduction: some View {
        VStack(spacing: theme.metrics.itemSpacing) {
            mark
            foreground(title)
            foreground(tagline)
            foreground(actions)
        }
    }

    private func foreground(_ content: some View) -> some View {
        Group(subviews: content) { subviews in
            if !subviews.isEmpty {
                VStack(spacing: theme.metrics.itemSpacing) { subviews }
                    .anchorPreference(key: Starfield.Clearances.self, value: .bounds) { [$0] }
            }
        }
    }

    // --- [RECENTS]

    private var missingSelection: Recent.ID? {
        let requested = selection
        return validSelection(requested) == nil ? requested : nil
    }

    private var recentSelection: Binding<Recent.ID?> {
        Binding(
            get: { validSelection(selection) },
            set: { id, transaction in
                guard id != selection, id == validSelection(id) else { return }
                $selection.transaction(transaction).wrappedValue = id
            },
        )
    }

    private var recentItems: some View {
        List(recents.values, selection: recentSelection) { item in
            row(item)
                .accessibilityAction {
                    if isEnabled { onOpen(item) }
                }
        }
        .accessibilityLabel(recentLabel)
        .listStyle(.sidebar)
        .onKeyPress(.return, phases: .down) { press in
            guard isEnabled, press.modifiers.isEmpty, let selection, let recent = recents[selection] else { return .ignored }
            onOpen(recent)
            return .handled
        }
        .contextMenu(forSelectionType: Recent.ID.self) { _ in
            EmptyView()
        } primaryAction: { ids in
            if isEnabled, ids.count == 1, let id = ids.first, let recent = recents[id] { onOpen(recent) }
        }
    }

    private func validSelection(_ id: Recent.ID?) -> Recent.ID? {
        id.flatMap { recents[$0]?.id }
    }
}
