internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Color
public import CoreGraphics
internal import Desktop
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
    public static let standard = Self()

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
    public var shortcuts: [SystemWindowCommand: KeyChord]? = nil

    public var hoverDwell: HoverDwell {
        get { HoverDwell(enterDelay: hoverEnterDelay, exitDelay: hoverExitDelay) }
        set { (hoverEnterDelay, hoverExitDelay) = (newValue.enterDelay, newValue.exitDelay) }
    }

    mutating func clamp() {
        imageAspect = imageAspect.isFinite && imageAspect > 0 ? imageAspect : Self.standard.imageAspect
        tileWidthMultiplier = tileWidthMultiplier.isFinite && tileWidthMultiplier > 0 ? tileWidthMultiplier : Self.standard.tileWidthMultiplier
        previewMaxPixelDimension = previewMaxPixelDimension.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.previewMaxPixelDimension)
        tileMaxPixelDimension = tileMaxPixelDimension.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.tileMaxPixelDimension)
        maximumCachedTiles = max(1, maximumCachedTiles)
        maximumCacheBytes = max(1, maximumCacheBytes)
        previewDelay = max(.zero, previewDelay)
        previewHeightInTiles = previewHeightInTiles.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.previewHeightInTiles)
        previewWidthFraction = previewWidthFraction.clamped(to: 0...1, fallback: Self.standard.previewWidthFraction)
        let dwell = hoverDwell
        (hoverEnterDelay, hoverExitDelay) = (dwell.enterDelay, dwell.exitDelay)
        selectedBorderWidthMultiplier = selectedBorderWidthMultiplier.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.selectedBorderWidthMultiplier)
    }
}

struct SwitcherPanelView: View {
    private enum FocusField: Hashable {
        case selection
        case search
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
    @State private var edit: (session: UInt64, text: String, ordinal: UInt64, submits: Bool)?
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

    private var pending: (session: UInt64, text: String, ordinal: UInt64, submits: Bool)? { edit.flatMap { $0.session == state.id ? $0 : nil } }

    private var query: Binding<String> {
        Binding(
            get: { pending?.text ?? state.query },
            set: { text in
                let last = max(state.queryOrdinal, pending?.ordinal ?? 0)
                let ordinal = last == .max ? last : last + 1
                edit = (state.id, text, ordinal, false)
                dispatch(.query(text, ordinal: ordinal))
            })
    }

    static func preferredSize(in available: CGSize, columns: Int, configuration: SwitcherConfiguration, environment: EnvironmentValues) -> CGSize {
        let theme = environment.theme
        let context = environment.fontResolutionContext
        let spacing = theme.spacing
        let screen = available.width > 0 ? available.width : .infinity
        let content = CGSize(width: max(0, screen - 2 * spacing.contentPadding), height: CGFloat.infinity)
        let layout = SwitcherTileLayout(size: content, columns: columns, theme: theme, context: context, configuration: configuration, ideal: true)
        let width = min(screen, layout.contentWidth + 2 * spacing.contentPadding)
        func line(_ font: Font) -> CGFloat {
            let face = font.resolve(in: context).ctFont as NSFont
            return (face.ascender - face.descender + face.leading).rounded(.up)
        }
        let caption = line(theme.typography.caption)
        let labels = line(theme.typography.callout) + spacing.xxs + line(theme.typography.caption2)
        let roster = layout.imageSize.height + spacing.xs + labels + 2 * spacing.sm
        let rows = [line(theme.typography.body) + 2 * spacing.sm, caption + 2 * spacing.xs, layout.previewHeight, roster, caption + 2 * spacing.xxs]
        let height = rows.reduce(0, +) + CGFloat(rows.count - 1) * spacing.item + 2 * spacing.contentPadding
        return CGSize(width: width, height: available.height > 0 ? min(available.height, height) : height)
    }

    // --- [CONTENT]

    var body: some View {
        GeometryReader { geometry in
            let items = state.groups.map(\.representative)
            let preview = hovered.flatMap { target in items.first { $0.target == target } } ?? selected
            let content = CGSize(width: max(0, geometry.size.width - 2 * theme.spacing.contentPadding), height: max(0, geometry.size.height - 2 * theme.spacing.contentPadding))
            let layout = SwitcherTileLayout(size: content, columns: policy.switcherColumns, theme: theme, context: fontContext, configuration: configuration)
            let requests = demand(from: items, preview: preview, layout: layout)
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                search
                profileBar
                previewPane(preview).frame(maxHeight: layout.previewHeight)
                roster(layout)
                footer(count: items.count)
            }.padding(theme.spacing.contentPadding).frame(maxWidth: .infinity, maxHeight: .infinity).defaultFocus($field, defaultField).onChange(of: state.input, initial: true) { _, _ in
                field = defaultField
            }.onChange(of: layout.columns, initial: true) { _, columns in dispatch(.columns(columns)) }.onChange(of: state.id, initial: true) { _, _ in (edit, hovered, visible) = (nil, nil, []) }
                .onChange(of: state.queryOrdinal) { _, ordinal in
                    let acknowledged = pending.flatMap { $0.ordinal == ordinal ? $0 : nil }
                    edit = acknowledged == nil ? edit : nil
                    switch selected?.activation {
                    case let action? where acknowledged?.submits == true && !isComposing: dispatch(action)
                    case .some, nil: ()
                    }
                }.onChange(of: field) { _, focused in
                    switch (focused, state.input.hold) {
                    case (.search, .some): dispatch(.search)
                    default: ()
                    }
                }.onChange(of: selected?.target) { _, _ in hovered = nil }.onChange(of: state.profile.slot) { _, _ in hovered = nil }.onChange(of: items.map(\.target)) { _, _ in hovered = nil }.task(
                    id: requests
                ) { await thumbnails.follow(requests, requesting: requestingScreenCapture) { [capture] in await capture.thumbnails() } }.onDisappear { thumbnails.reset(session: state.id) }.onKeyPress(
                    phases: .down
                ) { press in !press.heldModifiers.isEmpty && !isComposing ? handleNavigation(press) : .ignored }.accessibilityAction(.escape) { dispatch(.cancel) }
        }.id(state.id).environment(\.themeAccent, accent)
    }

    private var search: some View {
        let shape = theme.surfaceShape(.control)
        return HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            TextField(LocalizedStringResource("Filter windows", bundle: .module), text: query).textFieldStyle(.plain).focused($field, equals: .search).onKeyPress(
                keys: [.upArrow, .downArrow], phases: [.down, .repeat]
            ) { press in press.heldModifiers.isEmpty && !isComposing && selected != nil ? handleNavigation(press) : .ignored }.onSubmit {
                switch (pending, selected?.activation) {
                case _ where isComposing: edit?.submits = false
                case (let draft?, _) where draft.ordinal > state.queryOrdinal: edit?.submits = true
                case (_, let action?): dispatch(action)
                case (_, nil): ()
                }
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
        let empty: LocalizedStringResource = state.query.isEmpty ? LocalizedStringResource("No windows", bundle: .module) : LocalizedStringResource("No matching windows", bundle: .module)
        return shape.fill(theme.colors.surface).overlay {
            switch candidate {
            case let candidate?: SwitcherPicture(candidate: candidate, outcome: outcome, quality: .preview)
            case nil: ContentUnavailableView { Label(empty, systemImage: state.query.isEmpty ? "macwindow" : "magnifyingglass") }
            }
        }.clipShape(shape).hairlineBorder(theme.colors.borderSubtle, in: shape).onGeometryChange(for: CGSize.self, of: \.size) { size in previewSize = size }.layoutPriority(-1).accessibilityElement(
            children: .ignore
        ).accessibilityLabel(candidate.map { item in Text("Preview of \(item.names.label)", bundle: .module) } ?? Text(empty)).accessibilityValue(outcome?.status ?? Text("")).allowsHitTesting(false)
    }

    private func roster(_ layout: SwitcherTileLayout) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: theme.spacing.item) {
                ForEach(state.groups, id: \.representative.target) { group in
                    let candidate = group.representative
                    SwitcherTile(
                        group: group, desktop: state.desktop(of: candidate), isSelected: candidate.target == selected?.target, isHovered: candidate.target == hovered, layout: layout,
                        borderWidthMultiplier: configuration.selectedBorderWidthMultiplier, picture: candidate.window.map { _ in thumbnails.picture(of: candidate.target, .tile) }, dispatch: dispatch
                    ).onHoverIntent(candidate.target, tracking: $hovered, dwell: configuration.hoverDwell)
                }
            }.scrollTargetLayout()
        }.scrollPosition($scroll).onScrollTargetVisibilityChange(idType: SwitcherCandidate.Target.self) { visible = Set($0) }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).fixedSize(
            horizontal: false, vertical: true
        ).focusable(!state.groups.isEmpty).focusEffectDisabled().focused($field, equals: .selection).accessibilityLabel(Text("Window results", bundle: .module)).onChange(
            of: selected?.target, initial: true
        ) { _, target in
            switch target {
            case let item?: scroll.scrollTo(id: item, anchor: .center)
            case nil: ()
            }
        }.onKeyPress(phases: [.down, .repeat]) { press in press.heldModifiers.isEmpty ? handleNavigation(press) : .ignored }
    }

    private func footer(count: Int) -> some View {
        HStack(spacing: theme.spacing.item) {
            selected.map { candidate in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.item) { SwitcherActions(candidate: candidate, shortcuts: configuration.commandShortcuts, dispatch: dispatch) }.buttonStyle(.borderless).fixedSize()
                    Menu {
                        SwitcherActions(candidate: candidate, dispatch: dispatch)
                    } label: {
                        Label(LocalizedStringResource("Window actions", bundle: .module), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    }.menuStyle(.button).buttonStyle(.borderless).help(Text("Window actions", bundle: .module))
                }
            }
            Spacer(minLength: 0)
            thumbnails.missing != nil
                ? Button(LocalizedStringResource("Show Window Previews…", bundle: .module)) {
                    dispatch(.cancel)
                    let open = { @MainActor @Sendable [openURL] in openURL(Permission.screenCapture.settingsURL) }
                    switch dismissPanel {
                    case let dismiss?: dismiss(then: open)
                    case nil: open()
                    }
                }.buttonStyle(.borderless).help(Text("Opens the Screen Recording settings, where this app can be turned on.", bundle: .module)) : nil
            Text("^[\(count) result](inflect: true)", bundle: .module).fixedSize().monospacedDigit().foregroundStyle(theme.colors.secondary)
        }.font(theme.typography.caption)
    }

    // --- [INTERACTION]

    private var pressedCommand: SwitcherEvent.Action? {
        switch (state.input.hold, selected, NSApplication.shared.currentEvent.flatMap({ SystemShortcut(event: $0) })) {
        case (nil, let candidate?, let pressed?):
            let bindings = configuration.switcherShortcuts(on: KeyboardLayout.layouts())
            return bindings.first { $0.key.matches(pressed) && candidate.windowActions.contains($0.value) }.map { .perform($0.value, on: candidate.target) }
        default: return nil
        }
    }

    private func handleNavigation(_ press: KeyPress) -> KeyPress.Result {
        let action: SwitcherEvent.Action? =
            switch press.key {
            case _ where !press.heldModifiers.isEmpty: press.phase == .down ? pressedCommand : nil
            case .leftArrow: .navigate(layoutDirection == .leftToRight ? .left : .right)
            case .rightArrow: .navigate(layoutDirection == .leftToRight ? .right : .left)
            case .upArrow: .navigate(.up)
            case .downArrow: .navigate(.down)
            case .home: .navigate(.first)
            case .end: .navigate(.last)
            case _ where press.phase != .down: nil
            case .return, .space: selected?.activation
            case KeyEquivalent("/"): .search
            case let key where key.character.isASCII: profiles.first { $0.slot == key.character.wholeNumberValue }.map { .profile($0.slot) } ?? pressedCommand
            default: pressedCommand
            }
        switch action {
        case .search:
            field = .search
            return .handled
        case let action?:
            dispatch(action)
            return .handled
        case nil: return .ignored
        }
    }

    // --- [CAPTURE]

    private func previewOutcome(of target: SwitcherCandidate.Target) -> SwitcherThumbnails.Outcome? {
        let (preview, tile) = (thumbnails.picture(of: target, .preview).outcome, thumbnails.picture(of: target, .tile).outcome)
        let shown = preview?.captured == nil && tile?.captured != nil ? tile : preview
        return thumbnails.isDenied ? .noPermission : shown
    }

    private func demand(from items: [SwitcherCandidate], preview: SwitcherCandidate?, layout: SwitcherTileLayout) -> SwitcherThumbnailDemand {
        let scale = window?.backingScaleFactor ?? destination.drawingScale
        let screens = displays.keyed(by: \.id)
        let sources = items.compactMap(\.window).map { snapshot in
            let display = screens[snapshot.displayID]
            return SwitcherThumbnail.Source(snapshot, on: display, scale: display?.drawingScale ?? scale)
        }.keyed(by: \.target)
        func request(_ candidate: SwitcherCandidate, in box: CGSize, quality: SwitcherThumbnail.Quality) -> SwitcherThumbnail? {
            sources[candidate.target].flatMap { source in SwitcherThumbnail(source: source, box: box, at: scale, quality: quality, configuration: configuration) }
        }
        let maximumTiles = configuration.maximumCachedTiles
        let neighbors = min(layout.columns, maximumTiles)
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
    let width: CGFloat
    let contentWidth: CGFloat
    let imageSize: CGSize
    let previewHeight: CGFloat

    init(size: CGSize, columns requested: Int, theme: Theme, context: Font.Context, configuration: SwitcherConfiguration, ideal: Bool = false) {
        let gap = theme.spacing.item
        let padding = 2 * theme.spacing.sm
        let minimum = configuration.tileWidthMultiplier * theme.typography.callout.resolve(in: context).pointSize + padding
        let fitting = Int(exactly: ((size.width + gap) / (minimum + gap)).rounded(.down))
        columns = max(1, min(requested, fitting ?? requested))
        let gaps = gap * CGFloat(columns - 1)
        contentWidth = ideal ? min(size.width, minimum * CGFloat(columns) + gaps) : size.width
        width = max(0, (contentWidth - gaps) / CGFloat(columns))
        let imageWidth = max(0, width - padding)
        imageSize = CGSize(width: imageWidth, height: min(size.height / configuration.previewHeightInTiles, imageWidth / configuration.imageAspect))
        previewHeight = min(configuration.previewHeightInTiles * imageSize.height, contentWidth * configuration.previewWidthFraction / configuration.imageAspect)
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
        let subtitles = [subtitle.map { name in Text(verbatim: name) }, desktop?.title].compactMap(\.self)
        let facts: [(visible: Bool, text: Text)] = [
            (count > 1, Text("^[\(count) window](inflect: true)", bundle: .module)), (isMinimized, Text("Minimized", bundle: .module)), (isHidden, Text("Hidden", bundle: .module))
        ]
        let statusSymbol: String? = isMinimized ? "minus.circle" : isHidden ? "eye.slash" : nil
        let stated = subtitles + facts.filter(\.visible).map(\.text)
        let summary = stated.dropFirst().reduce(stated.first ?? Text(verbatim: "")) { text, value in Text("\(text), \(value)", bundle: .module) }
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
                            desktop.map { desktop in badge(desktop.title) }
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
                    statusSymbol.map { name in Image(systemName: name).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).accessibilityHidden(true) }
                }
            }.padding(theme.spacing.sm).frame(width: layout.width).background(fill, in: shape).hairlineBorder(border, in: shape, widthMultiplier: borderWidth).contentShape(shape)
        }.buttonStyle(.plain).disabled(candidate.activation == nil).help(label).accessibilityLabel(Text(verbatim: label)).accessibilityValue(summary).accessibilityAddTraits(trait).accessibilityActions
        { SwitcherActions(candidate: candidate, dispatch: dispatch) }.contextMenu { SwitcherActions(candidate: candidate, dispatch: dispatch) }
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
                    Image(systemName: candidate.window == nil ? "app" : "macwindow").font(quality == .preview ? theme.typography.largeTitle : theme.typography.title2).foregroundStyle(
                        theme.colors.secondary
                    ).accessibilityHidden(true)
                }
                (quality == .preview ? outcome?.status : nil)?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }.onChange(of: candidate.target, initial: true) { icon = candidate.applicationIcon }
        }
    }
}

private struct SwitcherActions: View {
    let candidate: SwitcherCandidate
    var shortcuts: [SystemWindowCommand: KeyChord] = [:]
    let dispatch: @MainActor (SwitcherEvent.Action) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        ForEach(candidate.windowActions, id: \.self) { action in
            Button(role: action == .quit ? .destructive : nil) {
                dispatch(.perform(action, on: candidate.target))
            } label: {
                HStack(spacing: theme.spacing.xxs) {
                    Text(action.traits.title)
                    shortcuts[action].flatMap { CommandShortcut($0) }.map { ShortcutBadge($0).accessibilityHidden(true) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SwitcherThumbnails.Outcome {
    fileprivate var status: Text? {
        switch self {
        case .noPermission: Text("Screen recording access required", bundle: .module)
        case .noFrame, .stale: Text("Preview unavailable", bundle: .module)
        case .captured: nil
        }
    }
}

extension SwitcherState.Desktop {
    fileprivate var title: Text {
        switch self {
        case .ordinal(let ordinal): Text("Desktop \(ordinal)", bundle: .module)
        case .fullscreen: Text("Full Screen", bundle: .module)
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
