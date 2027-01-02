internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Color
public import CoreGraphics
public import Desktop
public import Encoding
public import Interface
public import Keyboard
internal import MemberwiseInit
internal import Privacy
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct SwitcherConfiguration: Equatable, Sendable {
    public var axis: LayoutAxis = .horizontal
    public var visibleRows = 3
    public var previewEdge: Direction = .up
    public var imageAspect: CGFloat = 16 / 10
    public var tileWidthMultiplier: CGFloat = 12
    public var previewMaxPixelDimension: CGFloat = 2_048
    public var tileMaxPixelDimension: CGFloat = 512
    public var maximumCachedTiles = 32
    public var maximumCacheBytes: Int = 32 * 1_024 * 1_024
    public var selectedBorderWidthMultiplier: CGFloat = 2
    public var previewHeightInTiles: CGFloat = 3
    public var previewWidthFraction: CGFloat = 0.5
    @Init(.public) @Seconds private var hoverEnterDelay: Duration = HoverDwell.asymmetric.enterDelay
    @Init(.public) @Seconds private var hoverExitDelay: Duration = HoverDwell.asymmetric.exitDelay
    @Init @Seconds public var previewDelay: Duration = .milliseconds(80)
    public var shortcuts: [SystemWindowCommand: KeyChord] = [
        .close: KeyChord(Key("w"), [.command]), .minimize: KeyChord(Key("m"), [.command]), .minimizeOthers: KeyChord(Key("m"), [.command, .option]), .fullscreen: KeyChord(Key("f"), [.command]),
        .hide: KeyChord(Key("h"), [.command]), .quit: KeyChord(Key("q"), [.command])
    ]

    public var hoverDwell: HoverDwell {
        get { HoverDwell(enterDelay: hoverEnterDelay, exitDelay: hoverExitDelay) }
        set { (hoverEnterDelay, hoverExitDelay) = (newValue.enterDelay, newValue.exitDelay) }
    }

    mutating func clamp() {
        let standard = Self()
        let atLeastOne = 1...CGFloat.greatestFiniteMagnitude
        imageAspect = imageAspect.isFinite && imageAspect > 0 ? imageAspect : standard.imageAspect
        tileWidthMultiplier = tileWidthMultiplier.isFinite && tileWidthMultiplier > 0 ? tileWidthMultiplier : standard.tileWidthMultiplier
        previewMaxPixelDimension = previewMaxPixelDimension.clamped(to: atLeastOne, fallback: standard.previewMaxPixelDimension)
        tileMaxPixelDimension = tileMaxPixelDimension.clamped(to: atLeastOne, fallback: standard.tileMaxPixelDimension)
        selectedBorderWidthMultiplier = selectedBorderWidthMultiplier.clamped(to: atLeastOne, fallback: standard.selectedBorderWidthMultiplier)
        previewHeightInTiles = previewHeightInTiles.clamped(to: atLeastOne, fallback: standard.previewHeightInTiles)
        previewWidthFraction = previewWidthFraction.clamped(to: 0...1, fallback: standard.previewWidthFraction)
        (visibleRows, maximumCachedTiles, maximumCacheBytes) = (max(1, visibleRows), max(1, maximumCachedTiles), max(1, maximumCacheBytes))
        previewDelay = max(.zero, previewDelay)
        let dwell = hoverDwell
        (hoverEnterDelay, hoverExitDelay) = (dwell.enterDelay, dwell.exitDelay)
    }
}

struct SwitcherPanelView: View {
    private enum FocusField: Hashable {
        case selection
        case search
    }

    private struct QueryDraft {
        let session: UInt64
        let text: String
        let ordinal: UInt64
        var submits = false
    }

    let state: SwitcherState
    let policy: DesktopPolicy
    let configuration: SwitcherConfiguration
    let accent: AdaptiveColor?
    let displays: [Desktop.Display]
    let destination: Desktop.Display
    let thumbnails: SwitcherThumbnails
    let capture: CaptureService
    let requestingScreenCapture: Bool
    let dispatch: @MainActor (SwitcherEvent.Action) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.windowObserver) private var window
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dismissPanel) private var dismissPanel
    @Environment(\.openURL) private var openURL

    @FocusState private var field: FocusField?
    @State private var hovered: SwitcherCandidate.Target?
    @State private var visible: Set<SwitcherCandidate.Target> = []
    @State private var previewSize = CGSize.zero
    @State private var edit: QueryDraft?
    @State private var scroll = ScrollPosition(idType: SwitcherCandidate.Target.self)

    static var profile: PanelProfile {
        var profile = PanelProfile.popover
        (profile.level, profile.chrome) = (.floating, PanelProfile.launcher.chrome)
        return profile
    }

    private var selected: SwitcherCandidate? { state.selectedCandidate }
    private var defaultField: FocusField { state.input.hold == nil ? .search : .selection }
    private var profiles: [SwitcherProfile] { policy.switcherProfiles.uniqued(on: \.slot) }
    private var capturesAreVisible: Bool { window?.visibility.isEffectivelyVisible == true }
    private var isComposing: Bool { window.flatMap { NSApplication.shared.window(withWindowNumber: $0.windowNumber)?.firstResponder as? any NSTextInputClient }?.hasMarkedText() == true }

    private var pending: QueryDraft? { edit.flatMap { $0.session == state.id ? $0 : nil } }

    private var query: Binding<String> {
        Binding(
            get: { pending?.text ?? state.query },
            set: { text in
                let last = max(state.queryOrdinal, pending?.ordinal ?? 0)
                let ordinal = last == .max ? last : last + 1
                edit = QueryDraft(session: state.id, text: text, ordinal: ordinal)
                dispatch(.query(text, ordinal: ordinal))
            })
    }

    static func preferredSize(in available: CGSize, columns: Int, configuration: SwitcherConfiguration, environment: EnvironmentValues) -> CGSize {
        let (theme, context) = (environment.theme, environment.fontResolutionContext)
        let spacing = theme.spacing
        let screen = CGSize(width: available.width > 0 ? available.width : .greatestFiniteMagnitude, height: available.height > 0 ? available.height : .greatestFiniteMagnitude)
        let content = CGSize(width: max(0, screen.width - 2 * spacing.contentPadding), height: .greatestFiniteMagnitude)
        let layout = SwitcherTileLayout(size: content, columns: columns, theme: theme, context: context, configuration: configuration, ideal: true)
        let caption = theme.typography.caption.lineHeight(in: context)
        let windows = configuration.previewEdge.axis == .horizontal ? [max(layout.preview.height, layout.rosterHeight)] : [layout.preview.height, layout.rosterHeight]
        let rows = [theme.typography.body.lineHeight(in: context) + 2 * spacing.sm, caption + 2 * spacing.xs] + windows + [caption + 2 * spacing.xxs]
        let height = rows.reduce(0, +) + CGFloat(rows.count - 1) * spacing.item + 2 * spacing.contentPadding
        return CGSize(width: min(screen.width, layout.contentWidth + 2 * spacing.contentPadding), height: min(screen.height, height))
    }

    // --- [CONTENT]

    var body: some View {
        GeometryReader { geometry in
            let items = state.groups.map(\.representative)
            let preview = hovered.flatMap { target in items.first { $0.target == target } } ?? selected
            let content = CGSize(width: max(0, geometry.size.width - 2 * theme.spacing.contentPadding), height: max(0, geometry.size.height - 2 * theme.spacing.contentPadding))
            let layout = SwitcherTileLayout(size: content, columns: policy.switcherColumns, theme: theme, context: fontContext, configuration: configuration)
            let requests = demand(from: items, preview: preview, layout: layout)
            let edge = configuration.previewEdge
            let isBeside = edge.axis == .horizontal
            let isLeading = edge == edge.axis.edges.near
            let windows = isBeside ? AnyLayout(HStackLayout(alignment: .top, spacing: theme.spacing.item)) : AnyLayout(VStackLayout(alignment: .leading, spacing: theme.spacing.item))
            let pane = previewPane(preview).frame(maxWidth: isBeside ? layout.preview.width : nil, maxHeight: layout.preview.height)
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                search
                profileBar
                windows {
                    isLeading ? pane : nil
                    roster(layout).frame(maxHeight: isBeside ? nil : layout.rosterHeight)
                    isLeading ? nil : pane
                }
                footer(count: items.count)
            }.padding(theme.spacing.contentPadding).frame(maxWidth: .infinity, maxHeight: .infinity).defaultFocus($field, defaultField).onChange(of: state.input, initial: true) { _, _ in
                field = defaultField
            }.onChange(of: layout.columns, initial: true) { _, columns in dispatch(.columns(columns)) }.onChange(of: state.id, initial: true) { _, _ in (edit, hovered, visible) = (nil, nil, []) }
                .onChange(of: state.queryOrdinal) { _, ordinal in
                    let acknowledged = pending.flatMap { $0.ordinal == ordinal ? $0 : nil }
                    edit = acknowledged == nil ? edit : nil
                    perform(acknowledged?.submits == true && !isComposing ? selected?.activation : nil)
                }.onChange(of: field) { _, focused in perform(focused == .search && state.input.hold != nil ? .search : nil) }.onChange(of: selected?.target) { _, _ in hovered = nil }.onChange(
                    of: state.profile.slot
                ) { _, _ in hovered = nil }.onChange(of: items.map(\.target)) { _, _ in hovered = nil }.task(id: requests) {
                    await thumbnails.follow(requests, requesting: requestingScreenCapture) { [capture] in await capture.thumbnails() }
                }.onDisappear { thumbnails.reset(session: state.id) }.onKeyPress(phases: .down) { press in perform(press.heldModifiers.isEmpty || isComposing ? nil : action(for: press)) }
                .accessibilityAction(.escape) { dispatch(.cancel) }
        }.id(state.id).environment(\.themeAccent, accent)
    }

    private var search: some View {
        let shape = theme.surfaceShape(.control)
        return HStack(spacing: theme.spacing.sm) {
            Image(systemName: theme.symbols.search.name).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            TextField(LocalizedStringResource("Filter windows", bundle: .module), text: query).textFieldStyle(.plain).focused($field, equals: .search).onKeyPress(
                keys: [.upArrow, .downArrow], phases: [.down, .repeat]
            ) { press in perform(press.heldModifiers.isEmpty && !isComposing && selected != nil ? action(for: press) : nil) }.onSubmit {
                let waits = pending.map { draft in draft.ordinal > state.queryOrdinal } == true
                edit?.submits = waits && !isComposing
                perform(waits || isComposing ? nil : selected?.activation)
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).background(theme.colors.surface, in: shape).hairlineBorder(
            field == .search ? accent ?? theme.colors.accent : theme.colors.borderSubtle, in: shape
        ).foregroundStyle(theme.colors.primary)
    }

    private var profileBar: some View {
        ScrollViewReader { position in
            ScrollView(.horizontal) {
                HStack(spacing: theme.spacing.xs) {
                    ForEach(profiles, id: \.slot) { profile in
                        let colors = theme.colors
                        let (text, fill, border, trait) =
                            profile.slot == state.profile.slot
                            ? (colors.primary, colors[.selected], accent ?? colors.accent, AccessibilityTraits.isSelected) : (colors.secondary, colors.surface, colors.borderSubtle, [])
                        Button {
                            dispatch(.profile(profile.slot))
                        } label: {
                            Text(verbatim: profile.title).font(theme.typography.caption.weight(.medium)).foregroundStyle(text).padding(.horizontal, theme.spacing.sm).padding(
                                .vertical, theme.spacing.xs
                            ).background(fill, in: .capsule).hairlineBorder(border, in: Capsule())
                        }.buttonStyle(.plain).id(profile.slot).accessibilityAddTraits(trait)
                    }
                }
            }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).fixedSize(horizontal: false, vertical: true).accessibilityLabel(Text("Window filters", bundle: .module)).onChange(
                of: state.profile.slot, initial: true
            ) { _, slot in position.scrollTo(slot) }
        }
    }

    private func previewPane(_ candidate: SwitcherCandidate?) -> some View {
        let outcome = candidate.flatMap { item in item.window == nil ? nil : previewOutcome(of: item.target) }
        let shape = theme.surfaceShape(.panel)
        let (empty, symbol): (LocalizedStringResource, String) =
            state.query.isEmpty ? (.init("No windows", bundle: .module), "interface.window") : (.init("No matching windows", bundle: .module), theme.symbols.search.name)
        let label = candidate.map { item in Text("Preview of \(item.names.label)", bundle: .module) } ?? Text(empty)
        let status = outcome?.status(for: .preview) ?? Text("")
        return shape.fill(theme.colors.surface).overlay {
            switch candidate {
            case let candidate?: SwitcherPicture(candidate: candidate, outcome: outcome, quality: .preview)
            case nil:
                ContentUnavailableView {
                    Label {
                        Text(empty)
                    } icon: {
                        Image(systemName: symbol)
                    }
                }
            }
        }.clipShape(shape).hairlineBorder(theme.colors.borderSubtle, in: shape).onGeometryChange(for: CGSize.self, of: \.size) { size in previewSize = size }.layoutPriority(-1).accessibilityElement(
            children: .ignore
        ).accessibilityLabel(label).accessibilityValue(status).allowsHitTesting(false)
    }

    private func roster(_ layout: SwitcherTileLayout) -> some View {
        let isHorizontal = configuration.axis == .horizontal
        let tiles = ForEach(state.groups, id: \.representative.target) { group in
            let candidate = group.representative
            SwitcherTile(
                group: group, desktop: state.desktop(of: candidate), isSelected: candidate.target == selected?.target, isHovered: candidate.target == hovered, layout: layout,
                borderWidthMultiplier: configuration.selectedBorderWidthMultiplier, picture: candidate.window.map { _ in thumbnails.picture(of: candidate.target, .tile) }, dispatch: dispatch
            ).onHoverIntent(candidate.target, tracking: $hovered, dwell: configuration.hoverDwell)
        }
        return ScrollView(isHorizontal ? .horizontal : .vertical) {
            switch configuration.axis {
            case .horizontal: LazyHStack(alignment: .top, spacing: theme.spacing.item) { tiles }.scrollTargetLayout()
            case .vertical:
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(layout.width), spacing: theme.spacing.item), count: layout.columns), alignment: .leading, spacing: theme.spacing.item) { tiles }
                    .scrollTargetLayout()
            }
        }.scrollPosition($scroll).onScrollTargetVisibilityChange(idType: SwitcherCandidate.Target.self) { visible = Set($0) }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).fixedSize(
            horizontal: false, vertical: isHorizontal
        ).focusable(!state.groups.isEmpty).focusEffectDisabled().focused($field, equals: .selection).accessibilityLabel(Text("Window results", bundle: .module)).onChange(
            of: selected?.target, initial: true
        ) { _, target in scroll = target.map { item in ScrollPosition(id: item, anchor: .center) } ?? scroll }.onKeyPress(phases: [.down, .repeat]) { press in
            perform(press.heldModifiers.isEmpty ? action(for: press) : nil)
        }
    }

    private func footer(count: Int) -> some View {
        HStack(spacing: theme.spacing.item) {
            selected.map { candidate in
                let bound = candidate.windowActions.filter { action in configuration.shortcuts[action] != nil }
                return Group {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: theme.spacing.item) { SwitcherActions(candidate: candidate, actions: bound, shortcuts: configuration.shortcuts, dispatch: dispatch) }.fixedSize()
                        EmptyView()
                    }
                    Menu {
                        SwitcherMenu(candidate: candidate, dispatch: dispatch)
                    } label: {
                        Label(LocalizedStringResource("Window actions", bundle: .module), systemImage: theme.symbols.more.name).labelStyle(.iconOnly)
                    }.menuStyle(.button).fixedSize().help(Text("Window actions", bundle: .module))
                }
            }
            Spacer(minLength: 0)
            thumbnails.missing.flatMap { _ in Permission.screenCapture.settings.url }.map { settings in
                Button(LocalizedStringResource("Show Window Previews…", bundle: .module)) {
                    dispatch(.cancel)
                    let open = { @MainActor @Sendable [openURL] in openURL(settings) }
                    switch dismissPanel {
                    case let dismiss?: dismiss(then: open)
                    case nil: open()
                    }
                }.help(Text("Opens the Screen Recording settings, where this app can be turned on.", bundle: .module))
            }
            Text("^[\(count) result](inflect: true)", bundle: .module).fixedSize().monospacedDigit().foregroundStyle(theme.colors.secondary)
        }.buttonStyle(.borderless).font(theme.typography.caption)
    }

    // --- [INTERACTION]

    private var pressedCommand: SwitcherEvent.Action? {
        let pressed = state.input.hold == nil ? NSApplication.shared.currentEvent.flatMap { event in SystemShortcut(event: event) } : nil
        let bound = pressed.flatMap { pressed in
            configuration.shortcuts(on: KeyboardLayout.layouts()).first { shortcut, command in shortcut.matches(pressed) && selected?.windowActions.contains(command) == true }
        }
        return bound.map { _, command in .perform(command, on: selected?.target) }
    }

    private func action(for press: KeyPress) -> SwitcherEvent.Action? {
        let (left, right): (SwitcherNavigation, SwitcherNavigation) = layoutDirection == .leftToRight ? (.left, .right) : (.right, .left)
        let steps: [KeyEquivalent: SwitcherNavigation] = [.leftArrow: left, .rightArrow: right, .upArrow: .up, .downArrow: .down, .home: .first, .end: .last]
        let number = press.key.character.isASCII ? press.key.character.wholeNumberValue : nil
        return switch (press.key, press.heldModifiers.isEmpty ? steps[press.key] : nil) {
        case (_, let step?): .navigate(step)
        case _ where press.phase != .down: nil
        case _ where !press.heldModifiers.isEmpty: pressedCommand
        case (.return, _), (.space, _): selected?.activation
        case (KeyEquivalent("/"), _): .search
        default: profiles.first { profile in profile.slot == number }.map { profile in .profile(profile.slot) } ?? pressedCommand
        }
    }

    @discardableResult private func perform(_ action: SwitcherEvent.Action?) -> KeyPress.Result {
        field = action == .search ? .search : field
        return action.map(dispatch) == nil ? .ignored : .handled
    }

    // --- [CAPTURE]

    private func previewOutcome(of target: SwitcherCandidate.Target) -> SwitcherThumbnails.Outcome? {
        let (preview, tile) = (thumbnails.picture(of: target, .preview).outcome, thumbnails.picture(of: target, .tile).outcome)
        let shown = preview?.captured == nil && tile?.captured != nil ? tile : preview
        return thumbnails.isDenied ? .noPermission : shown
    }

    private func demand(from items: [SwitcherCandidate], preview: SwitcherCandidate?, layout: SwitcherTileLayout) -> SwitcherThumbnailDemand {
        let scale = window?.backingScaleFactor ?? CGFloat(destination.effectiveScale)
        let screens = displays.keyed(by: \.id)
        let sources = items.compactMap(\.window).map { snapshot in
            let display = screens[snapshot.displayID]
            return SwitcherThumbnail.Source(snapshot, on: display, scale: display.map { CGFloat($0.effectiveScale) } ?? scale)
        }.keyed(by: \.target)
        func request(_ candidate: SwitcherCandidate, in box: CGSize, quality: SwitcherThumbnail.Quality) -> SwitcherThumbnail? {
            sources[candidate.target].flatMap { source in SwitcherThumbnail(source: source, box: box, at: scale, quality: quality, configuration: configuration) }
        }
        let maximumTiles = configuration.maximumCachedTiles
        let neighbors = min(layout.columns * layout.rows, maximumTiles)
        let vicinity = items.dropFirst(max(0, state.selectedIndex - neighbors)).prefix(2 * min(neighbors, items.count / 2) + 1)
        let priority = chain([preview, selected].compactMap(\.self), chain(items.lazy.filter { candidate in visible.contains(candidate.target) }, vicinity)).lazy.uniqued(on: \.target)
        let immediate = preview.flatMap { candidate in request(candidate, in: previewSize, quality: .preview) }.map { [$0] } ?? []
        let tiles = priority.compactMap { candidate in request(candidate, in: layout.imageSize, quality: .tile) }.prefix(maximumTiles)
        return SwitcherThumbnailDemand(
            session: state.id, sources: Set(sources.values), requests: capturesAreVisible ? immediate + tiles : [],
            limits: .init(tiles: maximumTiles, bytes: configuration.maximumCacheBytes, previewDelay: configuration.previewDelay), destination: destination,
            isActive: window?.isActiveApplication == true)
    }
}

private struct SwitcherTileLayout {
    let columns: Int
    let rows: Int
    let width: CGFloat
    let contentWidth: CGFloat
    let imageSize: CGSize
    let preview: CGSize
    let rosterHeight: CGFloat

    init(size: CGSize, columns requested: Int, theme: Theme, context: Font.Context, configuration: SwitcherConfiguration, ideal: Bool = false) {
        let gap = theme.spacing.item
        let padding = 2 * theme.spacing.sm
        let minimum = configuration.tileWidthMultiplier * theme.typography.callout.resolve(in: context).pointSize + padding
        let isBeside = configuration.previewEdge.axis == .horizontal
        let room = isBeside ? max(0, size.width * (1 - configuration.previewWidthFraction) - gap) : size.width
        let fitting = Int(exactly: ((room + gap) / (minimum + gap)).rounded(.down))
        columns = max(1, min(requested, fitting ?? requested))
        rows = configuration.axis == .horizontal ? 1 : configuration.visibleRows
        let gaps = gap * CGFloat(columns - 1)
        let rosterWidth = ideal ? min(room, minimum * CGFloat(columns) + gaps) : room
        width = max(0, (rosterWidth - gaps) / CGFloat(columns))
        let imageWidth = max(0, width - padding)
        imageSize = CGSize(width: imageWidth, height: min(size.height / configuration.previewHeightInTiles, imageWidth / configuration.imageAspect))
        let limit = (isBeside ? size.width : rosterWidth) * configuration.previewWidthFraction
        let previewHeight = min(configuration.previewHeightInTiles * imageSize.height, limit / configuration.imageAspect)
        preview = CGSize(width: isBeside && !ideal ? limit : previewHeight * configuration.imageAspect, height: previewHeight)
        contentWidth = isBeside ? rosterWidth + gap + preview.width : rosterWidth
        let labels = theme.typography.callout.lineHeight(in: context) + theme.spacing.xxs + theme.typography.caption2.lineHeight(in: context)
        rosterHeight = CGFloat(rows) * (imageSize.height + theme.spacing.xs + labels + padding) + CGFloat(rows - 1) * gap
    }
}

private struct SwitcherTile: View {
    let group: SwitcherState.Group
    let desktop: SwitcherState.Desktop?
    let isSelected: Bool
    let isHovered: Bool
    let layout: SwitcherTileLayout
    let borderWidthMultiplier: CGFloat
    let picture: SwitcherThumbnails.Picture?
    let dispatch: @MainActor (SwitcherEvent.Action) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        let (candidate, count) = (group.representative, group.count)
        let (label, subtitle) = candidate.names
        let (isMinimized, isHidden) = (candidate.isMinimized, candidate.owner.isHidden)
        let facts: [LocalizedStringResource?] = [
            desktop?.title, count > 1 ? .init("^[\(count) window](inflect: true)", bundle: .module) : nil, isMinimized ? .init("Minimized", bundle: .module) : nil,
            isHidden ? .init("Hidden", bundle: .module) : nil
        ]
        let summary = ([subtitle].compacted() + facts.compacted().map { fact in String(AttributedString(localized: fact).characters) }).formatted(.list(type: .and, width: .narrow))
        let status: SystemWindowCommand? = isMinimized ? .minimize : isHidden ? .hide : nil
        let colors = theme.colors
        let (fill, border, borderWidth, trait) =
            isSelected ? (colors[.selected], colors.accent, borderWidthMultiplier, AccessibilityTraits.isSelected) : (isHovered ? colors[.hover] : colors.surface, colors.borderSubtle, 1, [])
        let shape = theme.surfaceShape(.card)
        let imageShape = theme.surfaceShape(.control)
        Button {
            dispatch(.activate(candidate.target))
        } label: {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                imageShape.fill(theme.colors.surface).overlay { SwitcherPicture(candidate: candidate, outcome: picture?.outcome, quality: .tile) }.frame(
                    width: layout.imageSize.width, height: layout.imageSize.height
                ).clipShape(imageShape).overlay(alignment: .topTrailing) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: theme.spacing.xxs) {
                            desktop.map { desktop in badge(Text(desktop.title)) }
                            count > 1 ? badge(Text(verbatim: "×\(count)")) : nil
                        }
                        EmptyView()
                    }.padding(theme.spacing.xs)
                }.accessibilityHidden(true)
                HStack(spacing: theme.spacing.xs) {
                    VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                        Text(verbatim: label).font(theme.typography.callout.weight(.medium)).foregroundStyle(theme.colors.primary)
                        Text(verbatim: subtitle ?? "").font(theme.typography.caption2).foregroundStyle(theme.colors.secondary)
                    }.lineLimit(1, reservesSpace: true)
                    Spacer(minLength: 0)
                    status.map { command in
                        Image(systemName: WindowCommand.system(command).descriptor.symbol).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                    }
                }
            }.padding(theme.spacing.sm).frame(width: layout.width).background(fill, in: shape).hairlineBorder(border, in: shape, widthMultiplier: borderWidth).contentShape(shape)
        }.buttonStyle(.plain).disabled(candidate.activation == nil).help(label).accessibilityLabel(Text(verbatim: label)).accessibilityValue(Text(verbatim: summary)).accessibilityAddTraits(trait)
            .accessibilityActions { SwitcherActions(candidate: candidate, actions: candidate.windowActions, dispatch: dispatch) }.contextMenu { SwitcherMenu(candidate: candidate, dispatch: dispatch) }
    }

    private func badge(_ title: Text) -> some View {
        title.font(theme.typography.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(theme.colors.primary).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs)
            .background(theme.colors.overlay, in: .capsule)
    }
}

private struct SwitcherPicture: View {
    let candidate: SwitcherCandidate
    let outcome: SwitcherThumbnails.Outcome?
    let quality: SwitcherThumbnail.Quality

    @Environment(\.theme) private var theme

    @State private var icon: NSImage?

    var body: some View {
        switch outcome?.captured {
        case let image?: Image(decorative: image, scale: 1).resizable().scaledToFit()
        case nil:
            VStack(spacing: theme.spacing.xs) {
                switch icon {
                case let icon?: Image(nsImage: icon).resizable().scaledToFit().frame(width: theme.spacing.xxl, height: theme.spacing.xxl).accessibilityHidden(true)
                case nil:
                    Image(systemName: candidate.window == nil ? theme.symbols.application.name : "interface.window").textRole(quality.placeholder).foregroundStyle(theme.colors.secondary)
                        .accessibilityHidden(true)
                }
                outcome?.status(for: quality)?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }.onChange(of: candidate.target, initial: true) { icon = candidate.applicationIcon }
        }
    }
}

private struct SwitcherActions: View {
    let candidate: SwitcherCandidate
    let actions: [SystemWindowCommand]
    var shortcuts: [SystemWindowCommand: KeyChord] = [:]
    let dispatch: @MainActor (SwitcherEvent.Action) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        ForEach(actions, id: \.self) { action in
            Button(role: action == .quit ? .destructive : nil) {
                dispatch(.perform(action, on: candidate.target))
            } label: {
                HStack(spacing: theme.spacing.xxs) {
                    Text(WindowCommand.system(action).descriptor.title)
                    shortcuts[action].flatMap { CommandShortcut($0) }.map { ShortcutBadge($0).accessibilityHidden(true) }
                }
            }
        }
    }
}

private struct SwitcherMenu: View {
    let candidate: SwitcherCandidate
    let dispatch: @MainActor (SwitcherEvent.Action) -> Void

    var body: some View {
        let (actions, layouts) = candidate.windowActions.partitioned { action in action.is(\.tile) }
        SwitcherActions(candidate: candidate, actions: actions, dispatch: dispatch)
        layouts.isEmpty ? nil : Menu(LocalizedStringResource("Move & Resize", bundle: .module)) { SwitcherActions(candidate: candidate, actions: layouts, dispatch: dispatch) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Font {
    fileprivate func lineHeight(in context: Font.Context) -> CGFloat {
        let face = resolve(in: context).ctFont as NSFont
        return (face.ascender - face.descender + face.leading).rounded(.up)
    }
}

extension SwitcherThumbnail.Quality { fileprivate var placeholder: Typography.Role { self == .preview ? .largeTitle : .title2 } }

extension SwitcherThumbnails.Outcome {
    fileprivate func status(for quality: SwitcherThumbnail.Quality) -> Text? {
        switch (quality, self) {
        case (.preview, .noPermission): Text("Screen recording access required", bundle: .module)
        case (.preview, .noFrame), (.preview, .stale): Text("Preview unavailable", bundle: .module)
        case (.tile, _), (_, .captured): nil
        }
    }
}

extension SwitcherState.Desktop {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .ordinal(let ordinal): .init("Desktop \(ordinal)", bundle: .module)
        case .fullscreen: .init("Full Screen", bundle: .module)
        }
    }
}

extension SwitcherCandidate {
    fileprivate var activation: SwitcherEvent.Action? {
        switch target {
        case .listing: nil
        case .application, .window: .activate(target)
        }
    }

    fileprivate var names: (label: String, subtitle: String?) {
        switch title {
        case "": (owner.name, nil)
        case owner.name: (title, nil)
        default: (title, owner.name)
        }
    }

    @MainActor fileprivate var applicationIcon: NSImage? {
        let captured = owner.running ?? owner.process.flatMap { process in try? RunningApplication(process) }
        return captured.flatMap { application in (try? application.requireLive()) == nil ? nil : application.application.icon }
    }
}
