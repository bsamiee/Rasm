import Algorithms
import AppKit
import Foundation
import OrderedCollections
public import SwiftUI

// --- [TYPES] ------------------------------------------------------------------------------

private enum TabFocus<ID: Hashable>: Hashable {
    case tab(ID)
    case rename(ID)

    var id: ID {
        switch self {
            case .tab(let id), .rename(let id): id
        }
    }
}

private enum TabStripPreference<Document: Identifiable, CollectionID: Hashable & Sendable>: PreferenceKey where Document.ID: Sendable {
    static var defaultValue: [CollectionID: [TabStrip<Document.ID>]] { [:] }

    static func reduce(value: inout [CollectionID: [TabStrip<Document.ID>]], nextValue: () -> [CollectionID: [TabStrip<Document.ID>]]) {
        value.merge(nextValue(), uniquingKeysWith: +)
    }
}

extension EnvironmentValues {
    @Entry fileprivate var documentTabReorderSpace: Namespace.ID?
}

// --- [MODELS] -----------------------------------------------------------------------------

public struct DocumentTabStatus: OptionSet, Sendable {
    // --- [FLAGS]

    public static let pinned = Self(rawValue: 1 << 0)
    public static let edited = Self(rawValue: 1 << 1)
    public static let loading = Self(rawValue: 1 << 2)

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    // --- [ACCESSIBILITY]

    fileprivate func accessibilityValue(locale: Locale) -> Text {
        let labels: [String] = [
            contains(.pinned) ? String(localized: "Pinned", bundle: .module, locale: locale) : nil,
            contains(.edited) ? String(localized: "Unsaved Changes", bundle: .module, locale: locale) : nil,
            contains(.loading) ? String(localized: "Loading", bundle: .module, locale: locale) : nil,
        ].compactMap(\.self)
        return Text(verbatim: labels.formatted(.list(type: .and).locale(locale)))
    }
}

private struct TabRename<ID: Hashable> {
    let id: ID
    let original: String
    let startsWithAccessibilityFocus: Bool
    var text: String
}

private struct TabStrip<ID: Hashable & Sendable>: Equatable, Sendable {
    let ids: OrderedSet<ID>
    let pinnedCount: Int
    let bounds: CGRect
    let isEnabled: Bool
}

private struct TabWidths: Equatable {
    let content: CGFloat
    let viewport: CGFloat
}

private struct TabPresentation<ID: Hashable>: Equatable {
    let ids: OrderedSet<ID>
    let selection: ID?
    let focus: TabFocus<ID>?
    let accessibilityFocus: TabFocus<ID>?
    let widths: TabWidths?
}

private struct TabStripLayout: Layout {
    let viewport: CGFloat?
    let spacing: CGFloat?

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        rows(in: subviews, height: proposal.height).reduce(into: CGSize.zero) { size, row in
            size.width += row.spacing + row.size.width
            size.height = max(size.height, row.size.height)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var x = bounds.minX
        var idealWidth: CGFloat = 0
        for row in rows(in: subviews, height: proposal.height) {
            x += row.spacing
            row.view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(row.size))
            x += row.size.width
            idealWidth += row.spacing + row.idealWidth
        }
        subviews.last?.place(at: bounds.origin, proposal: ProposedViewSize(width: idealWidth, height: bounds.height))
    }

    private func rows(in subviews: Subviews, height: CGFloat?) -> [(view: LayoutSubview, size: CGSize, idealWidth: CGFloat, spacing: CGFloat)] {
        let tabs = subviews.dropLast()
        return tabs.indices.map { index in
            let tab = tabs[index]
            let idealWidth = tab.sizeThatFits(.unspecified).width
            let width = min(idealWidth, viewport ?? idealWidth)
            let size = tab.sizeThatFits(ProposedViewSize(width: width, height: height))
            let preceding = index == tabs.startIndex ? 0 : spacing ?? tabs[index - 1].spacing.distance(to: tab.spacing, along: .horizontal)
            return (tab, CGSize(width: max(width, size.width), height: size.height), idealWidth, preceding)
        }
    }
}

// --- [COMPOSITION] ------------------------------------------------------------------------

public struct DocumentTabs<Document: Identifiable, CollectionID: Hashable & Sendable, TabLabel: View, TabActions: View>: View
where Document.ID: Sendable {
    // --- [CONTENT]

    private let documents: OrderedDictionary<Document.ID, (document: Document, status: DocumentTabStatus)>
    private let pinnedCount: Int
    private let title: KeyPath<Document, String>
    private let overflowLabel: Text
    private let collectionID: CollectionID?
    private let onClose: ((Document.ID) -> Void)?
    private let onRename: ((Document.ID, String) -> Void)?
    private let label: (Document) -> TabLabel
    private let actions: (Document) -> TabActions

    @Binding private var selection: Document.ID?
    @State private var stripWidth: CGFloat?
    @State private var idealStripWidth: CGFloat?
    @State private var widths: TabWidths?
    @State private var draft: TabRename<Document.ID>?
    @FocusState private var focus: TabFocus<Document.ID>?
    @AccessibilityFocusState private var accessibilityFocus: TabFocus<Document.ID>?
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.self) private var environment

    public init(
        _ documents: [Document],
        selection: Binding<Document.ID?>,
        title: KeyPath<Document, String>,
        overflowLabel: Text,
        status: (Document) -> DocumentTabStatus = { _ in [] },
        onClose: ((Document.ID) -> Void)? = nil,
        onRename: ((Document.ID, String) -> Void)? = nil,
        @ViewBuilder label: @escaping (Document) -> TabLabel,
        @ViewBuilder actions: @escaping (Document) -> TabActions,
    ) where CollectionID == ReorderableSingleCollectionIdentifier {
        self.init(
            documents,
            collectionID: nil,
            selection: selection,
            title: title,
            overflowLabel: overflowLabel,
            status: status,
            onClose: onClose,
            onRename: onRename,
            label: label,
            actions: actions,
        )
    }

    public init(
        _ documents: [Document],
        collectionID: CollectionID?,
        selection: Binding<Document.ID?>,
        title: KeyPath<Document, String>,
        overflowLabel: Text,
        status: (Document) -> DocumentTabStatus = { _ in [] },
        onClose: ((Document.ID) -> Void)? = nil,
        onRename: ((Document.ID, String) -> Void)? = nil,
        @ViewBuilder label: @escaping (Document) -> TabLabel,
        @ViewBuilder actions: @escaping (Document) -> TabActions,
    ) {
        let (pinned, unpinned) = documents.uniqued(on: \.id).map { document in
            (document.id, (document: document, status: status(document)))
        }.partitioned { _, tab in !tab.status.contains(.pinned) }
        self.documents = OrderedDictionary(uniqueKeysWithValues: chain(pinned, unpinned))
        pinnedCount = pinned.count
        self.collectionID = collectionID
        _selection = selection
        self.title = title
        self.overflowLabel = overflowLabel
        self.onClose = onClose
        self.onRename = onRename
        self.label = label
        self.actions = actions
    }

    public var body: some View {
        let selected = selection.flatMap { documents[$0]?.document.id }
        let presentation = TabPresentation(ids: documents.keys, selection: selected, focus: focus, accessibilityFocus: accessibilityFocus, widths: widths)
        return HStack(spacing: theme.metrics.itemSpacing) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    tabs
                }
                .scrollIndicators(.hidden, axes: .horizontal)
                .scrollEdgeEffectStyle(.soft, for: .horizontal)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .defaultScrollAnchor(.leading, for: .alignment)
                .onScrollGeometryChange(for: TabWidths.self) { geometry in
                    TabWidths(content: geometry.contentSize.width, viewport: geometry.containerSize.width)
                } action: { _, current in
                    widths = current
                }
                .onChange(of: presentation, initial: true) { previous, current in
                    if let selectedID = selection, previous.ids.contains(selectedID), !current.ids.contains(selectedID) {
                        selection = nil
                    }
                    let selected = selection.flatMap { current.ids.contains($0) ? $0 : nil }
                    let selectionChanged = previous.selection != selected
                    if let draft {
                        let lostFocus = previous.focus == .rename(draft.id) && current.focus != previous.focus
                        if lostFocus || !current.ids.contains(draft.id) || (selectionChanged && selected != draft.id) {
                            self.draft = nil
                        }
                    }
                    let removedFocus = previous.focus.flatMap { target in current.ids.contains(target.id) ? nil : target }
                    if let target = focus ?? removedFocus, selectionChanged || !current.ids.contains(target.id), draft == nil {
                        let replacement = selected ?? (current.ids.contains(target.id) ? target.id : nil)
                        focus = replacement.map(TabFocus.tab)
                    }
                    if let previousFocus = previous.accessibilityFocus, !current.ids.contains(previousFocus.id),
                        accessibilityFocus == nil || accessibilityFocus == previousFocus
                    {
                        accessibilityFocus = selected.map(TabFocus.tab)
                    }
                    let focused = focus.flatMap { target in current.ids.contains(target.id) ? target.id : nil }
                    let accessibilityTarget = accessibilityFocus.flatMap { target in current.ids.contains(target.id) ? target.id : nil }
                    let accessibilityChanged = accessibilityTarget != nil && previous.accessibilityFocus?.id != accessibilityTarget
                    let shouldReveal =
                        previous == current || previous.ids != current.ids || previous.widths != current.widths
                        || selectionChanged || accessibilityChanged || (focused != nil && focused != previous.focus?.id)
                    if let widths = current.widths, widths.viewport > 0,
                        shouldReveal,
                        let target = draft?.id ?? (selectionChanged ? selected : nil) ?? (accessibilityChanged ? accessibilityTarget : nil)
                            ?? focused ?? accessibilityTarget ?? selected
                    {
                        reader.scrollTo(target)
                    }
                }
                .onChange(of: environment.isEnabled) { _, enabled in if !enabled { draft = nil } }
                .onChange(of: onRename != nil) { _, canRename in if !canRename { draft = nil } }
                .background {
                    if let collectionID, let space = environment.documentTabReorderSpace {
                        GeometryReader { geometry in
                            let strip = TabStrip(
                                ids: documents.keys,
                                pinnedCount: pinnedCount,
                                bounds: geometry.frame(in: .named(space)),
                                isEnabled: environment.isEnabled,
                            )
                            Color.clear.preference(key: TabStripPreference<Document, CollectionID>.self, value: [collectionID: [strip]])
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
            }

            if documents.count > 1, let stripWidth, let idealStripWidth, idealStripWidth > stripWidth + environment.pixelLength {
                overflow
            }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in stripWidth = width }
    }

    // --- [STRIP]

    private var tabs: some View {
        let reservesDropArea = documents.isEmpty && collectionID != nil && environment.documentTabReorderSpace != nil
        let emptyHeight = reservesDropArea ? NSFont.systemFont(ofSize: NSFont.systemFontSize).boundingRectForFont.height : nil
        return TabStripLayout(viewport: widths?.viewport ?? stripWidth, spacing: theme.metrics.itemSpacing) {
            let rows = ForEach(documents.values.lazy.map(\.document)) { document in
                tab(document, status: documents[document.id]?.status ?? [])
                    .clipped()
                    .contentShape(.interaction, .rect)
                    .id(document.id)
            }
            if let collectionID {
                rows.reorderable(collectionID: collectionID)
            } else {
                rows.reorderable()
            }
            Color.clear
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in idealStripWidth = width }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(minHeight: emptyHeight)
        .padding(.vertical, reservesDropArea ? theme.metrics.contentPadding : 0)
    }

    private var overflow: some View {
        Menu {
            ForEach(documents.elements, id: \.key) { _, tab in
                let document = tab.document
                let selected = document.id == selection
                let name = Text(verbatim: document[keyPath: title])
                Button {
                    selection = document.id
                } label: {
                    if selected {
                        Label {
                            name
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    } else {
                        name
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityValue(tab.status.accessibilityValue(locale: environment.locale), isEnabled: !tab.status.isEmpty)
            }
        } label: {
            Image(systemName: "chevron.down")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(overflowLabel)
        .help(overflowLabel)
    }

    private func tab(_ document: Document, status state: DocumentTabStatus) -> some View {
        let id = document.id
        let name = document[keyPath: title]
        let isSelected = id == selection
        let isRenaming = id == draft?.id
        let shape = theme.metrics.surfaceShape
        let borderWidth = theme.metrics.borderWidth(in: environment)
        return HStack(spacing: 0) {
            selectButton(document, status: state)
                .opacity(isRenaming ? 0 : 1)
                .disabled(isRenaming)
                .accessibilityHidden(isRenaming)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    if isRenaming { renameEditor(id, title: name) }
                }
                .clipped()

            if let onClose {
                Button {
                    onClose(id)
                } label: {
                    Label {
                        Text("Close \(name)", bundle: .module)
                    } icon: {
                        Image(systemName: "xmark")
                    }
                    .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(Text("Close \(name)", bundle: .module))
                .fixedSize()
                .padding(.trailing, theme.metrics.contentPadding)
                .layoutPriority(1)
            }
        }
        .background(isSelected ? theme.colors.raisedSurface : .clear, in: shape)
        .overlay {
            if isSelected || focus == .tab(id) {
                shape.stroke(
                    environment.appearsActive ? theme.colors.accent : theme.colors.border,
                    lineWidth: borderWidth,
                )
                .padding(borderWidth / 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    private func selectButton(_ document: Document, status state: DocumentTabStatus) -> some View {
        let id = document.id
        let name = document[keyPath: title]
        let button = Button {
            selection = id
        } label: {
            HStack(spacing: theme.metrics.itemSpacing) {
                if state.contains(.pinned) {
                    Image(systemName: "pin.fill").accessibilityHidden(true)
                }
                label(document)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if state.contains(.loading) {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                } else if state.contains(.edited) {
                    Image(systemName: "circle.fill")
                        .imageScale(.small)
                        .foregroundStyle(theme.colors[.warning])
                        .accessibilityHidden(true)
                }
            }
            .padding(.all, theme.metrics.contentPadding)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: .tab(id))
        .accessibilityFocused($accessibilityFocus, equals: .tab(id))
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(state.accessibilityValue(locale: environment.locale), isEnabled: !state.isEmpty)
        .accessibilityAddTraits(id == selection ? .isSelected : [])
        .help(Text(verbatim: name))

        let renameKey = KeyEquivalent(Character(NSEvent.SpecialKey.f2.unicodeScalar))
        return
            button
            .simultaneousGesture(
                TapGesture(count: 2).onEnded { beginRename(id, title: name) },
                isEnabled: onRename != nil && environment.isEnabled,
            )
            .onKeyPress(renameKey, phases: .down) { press in
                guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]), onRename != nil else { return .ignored }
                beginRename(id, title: name)
                return .handled
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]), documents.count > 1,
                    let index = documents.index(forKey: id)
                else { return .ignored }
                let forward: KeyEquivalent = environment.layoutDirection == .leftToRight ? .rightArrow : .leftArrow
                let offset = press.key == forward ? 1 : documents.count - 1
                selection = documents.keys[(index + offset) % documents.count]
                return .handled
            }

            .contextMenu { tabActions(document) }
            .accessibilityActions { tabActions(document) }
    }

    @ViewBuilder
    private func tabActions(_ document: Document) -> some View {
        if onRename != nil {
            Button {
                beginRename(document.id, title: document[keyPath: title])
            } label: {
                Text("Rename Tab…", bundle: .module)
            }
        }
        if let onClose {
            Button {
                onClose(document.id)
            } label: {
                Text("Close Tab", bundle: .module)
            }
        }
        actions(document)
    }

    // --- [RENAMING]

    private func beginRename(_ id: Document.ID, title: String) {
        guard environment.isEnabled, onRename != nil, draft?.id != id else { return }
        draft = TabRename(id: id, original: title, startsWithAccessibilityFocus: accessibilityFocus == .tab(id), text: title)
    }

    private func renameEditor(_ id: Document.ID, title: String) -> some View {
        let text = Binding(
            get: {
                guard let draft, draft.id == id else { return title }
                return draft.text
            },
            set: { value in
                if draft?.id == id { draft?.text = value }
            },
        )
        return TextField(text: text) {
            Text("Rename \(title)", bundle: .module)
        }
        .textFieldStyle(.roundedBorder)
        .focused($focus, equals: .rename(id))
        .accessibilityFocused($accessibilityFocus, equals: .rename(id))
        .onAppear {
            focus = .rename(id)
            if draft?.startsWithAccessibilityFocus == true { accessibilityFocus = .rename(id) }
        }
        .onChange(of: title) {
            if draft?.id == id { finishRename(id) }
        }
        .onSubmit {
            guard let draft, draft.id == id else { return }
            finishRename(id)
            if draft.original == title, draft.text != title { onRename?(id, draft.text) }
        }
        .submitScope()
        .onKeyPress(.escape, phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
            finishRename(id)
            return .handled
        }
    }

    private func finishRename(_ id: Document.ID) {
        let restoresAccessibilityFocus = accessibilityFocus == .rename(id)
        draft = nil
        focus = .tab(id)
        if restoresAccessibilityFocus { accessibilityFocus = .tab(id) }
    }
}

private struct DocumentTabReordering<Document: Identifiable, CollectionID: Hashable & Sendable>: ViewModifier where Document.ID: Sendable {
    typealias Destination = ReorderDifference<Document.ID, CollectionID>.Destination

    let isEnabled: Bool
    let canMove: ([Document.ID], Destination) -> Bool
    let move: (ReorderDifference<Document.ID, CollectionID>) -> Void

    @Environment(\.isEnabled) private var isInteractive
    @Namespace private var space
    @State private var strips: [CollectionID: TabStrip<Document.ID>]?

    func body(content: Content) -> some View {
        let isActive = isEnabled && isInteractive && strips?.isEmpty == false
        return
            content
            .environment(\.documentTabReorderSpace, space)
            .onPreferenceChange(TabStripPreference<Document, CollectionID>.self) { registrations in
                let ids = registrations.values.joined().flatMap(\.ids)
                let unique = registrations.values.allSatisfy { entries in entries.count == 1 } && Set(ids).count == ids.count
                strips = unique ? registrations.compactMapValues(\.first) : nil
            }
            .transformPreference(TabStripPreference<Document, CollectionID>.self) { registrations in registrations.removeAll() }
            .contentShape(.interaction, .rect)
            .coordinateSpace(.named(space))
            .reorderContainer(for: Document.self, in: CollectionID.self, isEnabled: isActive) { difference in
                guard accepts(difference.sources, to: difference.destination) else { return }
                move(difference)
            }
            .dropConfiguration(dropConfiguration)
    }

    private func accepts(_ sources: [Document.ID], to destination: Destination) -> Bool {
        guard isEnabled, isInteractive, let strips, let strip = strips[destination.collectionID], strip.isEnabled else { return false }
        let identities = Set(sources)
        guard identities.count == sources.count else { return false }
        let movingPins = sources.compactMap { id -> Bool? in
            guard let source = strips.values.first(where: { strip in strip.isEnabled && strip.ids.contains(id) }),
                let index = source.ids.firstIndex(of: id)
            else { return nil }
            return index < source.pinnedCount
        }
        guard movingPins.count == sources.count, let first = movingPins.first, let last = movingPins.last,
            !movingPins.drop(while: \.self).contains(true)
        else { return false }

        let index: Int
        switch destination.position {
            case .before(let anchor):
                guard !identities.contains(anchor), let anchorIndex = strip.ids.firstIndex(of: anchor) else { return false }
                index = anchorIndex
            case .end:
                index = strip.ids.count
        }
        let earlierUnpinned = strip.ids[..<index].dropFirst(strip.pinnedCount)
        let laterPinned = strip.ids.prefix(strip.pinnedCount).dropFirst(index)
        guard !first || earlierUnpinned.allSatisfy(identities.contains),
            last || laterPinned.allSatisfy(identities.contains)
        else { return false }
        return canMove(sources, destination)
    }

    private func dropConfiguration(_ session: DropSession) -> DropConfiguration {
        guard session.suggestedOperations.contains(.move), let local = session.localSession, let strips else {
            return DropConfiguration(operation: .forbidden)
        }
        let sources = local.draggedItemIDs(for: Document.ID.self)
        let targets = strips.lazy.filter { _, strip in strip.bounds.contains(session.location) }.prefix(2)
        guard targets.count == 1, let target = targets.first else { return DropConfiguration(operation: .forbidden) }
        let destination =
            target.value.ids.isEmpty
            ? Destination(position: .end, collectionID: target.key)
            : session.reorderDestination(for: Document.self, in: CollectionID.self)
        guard let destination, destination.collectionID == target.key, accepts(sources, to: destination)
        else { return DropConfiguration(operation: .forbidden) }
        return target.value.ids.isEmpty ? DropConfiguration(operation: .move, destination: destination) : DropConfiguration(operation: .move)
    }
}

extension View {
    public func documentTabReordering<Document: Identifiable, CollectionID: Hashable & Sendable>(
        for _: Document.Type,
        in _: CollectionID.Type,
        isEnabled: Bool = true,
        canMove: @escaping ([Document.ID], ReorderDifference<Document.ID, CollectionID>.Destination) -> Bool,
        move: @escaping (ReorderDifference<Document.ID, CollectionID>) -> Void,
    ) -> some View where Document.ID: Sendable {
        modifier(DocumentTabReordering<Document, CollectionID>(isEnabled: isEnabled, canMove: canMove, move: move))
    }
}
