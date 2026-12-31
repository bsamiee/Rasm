internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Color
public import CoreGraphics
internal import Desktop
public import Encoding
internal import Interface
internal import Keyboard
internal import Privacy
internal import Processes
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct SwitcherConfiguration: Codable, Equatable, Sendable {
    public static let standard = Self()

    public var imageAspect: CGFloat = 16 / 10
    public var tileWidthMultiplier: CGFloat = 12
    public var previewMaxPixelDimension: CGFloat = 2_048
    public var tileMaxPixelDimension: CGFloat = 512
    public var maximumCachedTiles = 32
    public var maximumCacheBytes = 32 * 1_024 * 1_024
    public var selectedBorderWidthMultiplier: CGFloat = 2
    public var previewHeightInTiles: CGFloat = 3
    public var previewWidthFraction: CGFloat = 0.5
    @Seconds public var hoverEnterDelay: Duration = HoverDwell.asymmetric.enterDelay
    @Seconds public var hoverExitDelay: Duration = HoverDwell.asymmetric.exitDelay
    @Seconds public var previewDelay = Duration.milliseconds(80)

    public init() {}

    mutating func clamp() {
        imageAspect = imageAspect.isFinite && imageAspect > 0 ? imageAspect : Self.standard.imageAspect
        tileWidthMultiplier = tileWidthMultiplier.isFinite && tileWidthMultiplier > 0 ? tileWidthMultiplier : Self.standard.tileWidthMultiplier
        previewMaxPixelDimension = previewMaxPixelDimension.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.previewMaxPixelDimension)
        tileMaxPixelDimension = tileMaxPixelDimension.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.tileMaxPixelDimension)
        maximumCachedTiles = max(1, maximumCachedTiles)
        maximumCacheBytes = max(1_024, maximumCacheBytes)
        previewDelay = max(.zero, previewDelay)
        previewHeightInTiles = previewHeightInTiles.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.previewHeightInTiles)
        previewWidthFraction = previewWidthFraction.clamped(to: 0...1, fallback: Self.standard.previewWidthFraction)
        (hoverEnterDelay, hoverExitDelay) = (max(.zero, hoverEnterDelay), max(.zero, hoverExitDelay))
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
    var configuration = SwitcherConfiguration()
    let accent: AdaptiveColor?
    let displays: [Desktop.Display]
    var destination: Desktop.Display?
    let thumbnails: SwitcherThumbnails
    let capture: CaptureService
    var requestingScreenCapture = true
    let send: @Sendable (DesktopEvent) -> Void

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
    private var isComposing: Bool { (NSApplication.shared.window(withWindowNumber: window?.windowNumber ?? 0)?.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true }

    private var query: Binding<String> {
        Binding(
            get: { edit.flatMap { draft in draft.session == state.id ? draft.text : nil } ?? state.query },
            set: { text in
                let last = max(state.queryOrdinal, edit.flatMap { draft in draft.session == state.id ? draft.ordinal : nil } ?? 0)
                let ordinal = last == .max ? last : last + 1
                edit = (state.id, text, ordinal, false)
                dispatch(.query(text, ordinal: ordinal))
            })
    }

    static func preferredSize(in available: CGSize, columns: Int, configuration: SwitcherConfiguration = .standard, environment: EnvironmentValues = EnvironmentValues()) -> CGSize {
        let theme = environment.theme
        let context = environment.fontResolutionContext
        let spacing = theme.spacing
        let tile = SwitcherTileLayout.naturalTileWidth(in: theme, context: context, configuration: configuration)
        let screen = available.width > 0 ? available.width : .infinity
        let naturalColumns = SwitcherTileLayout.fitting(columns, in: screen - 2 * spacing.contentPadding, minimum: tile, gap: spacing.item)
        let naturalWidth = tile * CGFloat(naturalColumns) + spacing.item * CGFloat(naturalColumns - 1) + 2 * spacing.contentPadding
        let width = min(screen, naturalWidth)
        let controls = theme.typography.body.resolve(in: context).pointSize + 2 * theme.typography.caption.resolve(in: context).pointSize + 2 * spacing.sm
        let content = CGSize(width: max(0, width - 2 * spacing.contentPadding), height: CGFloat.infinity)
        let layout = SwitcherTileLayout(size: content, columns: naturalColumns, theme: theme, context: context, configuration: configuration)
        let height = layout.imageSize.height + layout.previewHeight + controls + 5 * spacing.section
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
            }.onChange(of: layout.columns, initial: true) { _, columns in dispatch(.columns(columns)) }.onChange(of: state.id, initial: true) { _, _ in (edit, visible) = (nil, []) }.onChange(
                of: state.queryOrdinal
            ) { _, ordinal in
                let acknowledged = edit.flatMap { draft in draft.session == state.id && draft.ordinal == ordinal ? draft : nil }
                edit = acknowledged == nil ? edit : nil
                switch selected?.activation {
                case let action? where acknowledged?.submits == true: dispatch(action)
                case .some, nil: ()
                }
            }.onChange(of: field) { _, focused in
                switch (focused, state.input.hold) {
                case (.search, .some): dispatch(.search)
                default: ()
                }
            }.onChange(of: selected?.target) { _, _ in hovered = nil }.onChange(
                of: state.profile.slot
            ) { _, _ in hovered = nil }.onChange(of: items.map(\.target)) { _, _ in hovered = nil }.task(id: requests) {
                await thumbnails.follow(requests, requesting: requestingScreenCapture) { [capture] in await capture.thumbnails() }
            }.onDisappear { thumbnails.reset(session: state.id) }.onKeyPress(phases: .down) { press in press.heldModifiers.contains(.command) && !isComposing ? handleNavigation(press) : .ignored }
                .accessibilityAction(.escape) { dispatch(.cancel) }
        }.environment(\.themeAccent, accent)
    }

    private var search: some View {
        let shape = theme.surfaceShape(.control)
        return HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            TextField(LocalizedStringResource("Filter windows", bundle: .module), text: query).textFieldStyle(.plain).focused($field, equals: .search).onKeyPress(
                keys: [.upArrow, .downArrow], phases: [.down, .repeat]
            ) { press in
                press.heldModifiers.isEmpty && !isComposing && selected != nil ? handleNavigation(press) : .ignored
            }.onSubmit {
                let isPending = edit.map { draft in draft.session == state.id && draft.ordinal > state.queryOrdinal } == true
                edit?.submits = isPending && !isComposing
                switch selected?.activation {
                case let action? where !isPending && !isComposing: dispatch(action)
                case .some, nil: ()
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
                        candidate: candidate, count: group.count, desktop: state.desktop(of: candidate), isSelected: candidate.target == selected?.target, isHovered: candidate.target == hovered,
                        layout: layout, borderWidthMultiplier: configuration.selectedBorderWidthMultiplier, picture: candidate.window.map { _ in thumbnails.picture(of: candidate.target, .tile) }, session: state.id, send: send
                    ).onHoverIntent(candidate.target, tracking: $hovered, dwell: HoverDwell(enterDelay: configuration.hoverEnterDelay, exitDelay: configuration.hoverExitDelay))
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
                    HStack(spacing: theme.spacing.item) { SwitcherActions(candidate: candidate, showsKeys: true, session: state.id, send: send) }.buttonStyle(.borderless).fixedSize()
                    Menu {
                        SwitcherActions(candidate: candidate, session: state.id, send: send)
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

    private func dispatch(_ action: SwitcherEvent.Action) { send(.input(.switcher(.acted(action, from: .panel(state.id))))) }

    private func handleNavigation(_ press: KeyPress) -> KeyPress.Result {
        let action: SwitcherEvent.Action? =
            switch (press.heldModifiers.isEmpty, press.key) {
            case (true, .leftArrow): .navigate(layoutDirection == .leftToRight ? .left : .right)
            case (true, .rightArrow): .navigate(layoutDirection == .leftToRight ? .right : .left)
            case (true, .upArrow): .navigate(.up)
            case (true, .downArrow): .navigate(.down)
            case (true, .home): .navigate(.first)
            case (true, .end): .navigate(.last)
            case (true, .return) where press.phase == .down, (true, .space) where press.phase == .down: selected?.activation
            case (true, KeyEquivalent("/")) where press.phase == .down: .search
            case (true, _) where press.phase == .down: profiles.first { profile in profile.digit == press.key }.map { profile in .profile(profile.slot) }
            case (false, _) where press.phase == .down && state.input.hold == nil:
                selected.flatMap { candidate in
                    candidate.windowActions.first { action in action.presentation.shortcut.map { shortcut in shortcut.key == press.key && shortcut.modifiers == press.heldModifiers } == true }.map {
                        action in .perform(action, on: candidate.target)
                    }
                }
            default: nil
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
        let scale = window?.backingScaleFactor ?? destination?.drawingScale ?? 1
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

private struct SwitcherTileLayout: Equatable {
    let columns: Int
    let width: CGFloat
    let imageSize: CGSize
    let previewHeight: CGFloat

    init(size: CGSize, columns requested: Int, theme: Theme, context: Font.Context, configuration: SwitcherConfiguration) {
        let gap = theme.spacing.item
        let minimum = Self.naturalTileWidth(in: theme, context: context, configuration: configuration)
        columns = Self.fitting(requested, in: size.width, minimum: minimum, gap: gap)
        width = max(0, (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns))
        let imageWidth = max(0, width - 2 * theme.spacing.sm)
        imageSize = CGSize(width: imageWidth, height: min(size.height / configuration.previewHeightInTiles, imageWidth / configuration.imageAspect))
        previewHeight = min(configuration.previewHeightInTiles * imageSize.height, size.width * configuration.previewWidthFraction / configuration.imageAspect)
    }

    static func naturalTileWidth(in theme: Theme, context: Font.Context, configuration: SwitcherConfiguration) -> CGFloat {
        configuration.tileWidthMultiplier * theme.typography.callout.resolve(in: context).pointSize + 2 * theme.spacing.sm
    }

    static func fitting(_ count: Int, in width: CGFloat, minimum: CGFloat, gap: CGFloat) -> Int {
        let fitting = Int(exactly: ((width + gap) / (minimum + gap)).rounded(.down))
        return max(1, min(count, fitting ?? DesktopPolicy.standard.switcherColumns))
    }
}

private struct SwitcherTile: View {
    let candidate: SwitcherCandidate
    let count: Int
    let desktop: SwitcherState.Desktop?
    let isSelected: Bool
    let isHovered: Bool
    let layout: SwitcherTileLayout
    let borderWidthMultiplier: CGFloat
    let picture: SwitcherThumbnails.Picture?
    let session: UInt64
    let send: @Sendable (DesktopEvent) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        let (label, subtitle) = candidate.names
        let (isMinimized, isHidden) = (candidate.isMinimized, candidate.owner.isHidden)
        let subtitles = [subtitle.map { name in Text(verbatim: name) }, desktop?.title].compactMap(\.self)
        let facts: [(visible: Bool, text: Text)] = [
            (count > 1, Text("^[\(count) window](inflect: true)", bundle: .module)), (isMinimized, Text("Minimized", bundle: .module)), (isHidden, Text("Hidden", bundle: .module))
        ]
        let statusSymbol: String? =
            switch (isMinimized, isHidden) {
            case (true, _): "minus.circle"
            case (false, true): "eye.slash"
            case (false, false): nil
            }
        let stated = subtitles + facts.filter(\.visible).map(\.text)
        let summary = stated.dropFirst().reduce(stated.first ?? Text(verbatim: "")) { text, value in Text("\(text), \(value)", bundle: .module) }
        let colors = theme.colors
        let (fill, border, borderWidth, trait) =
            isSelected ? (colors[.selected], colors.accent, borderWidthMultiplier, AccessibilityTraits.isSelected) : (isHovered ? colors[.hover] : colors.surface, colors.borderSubtle, 1, [])
        let shape = theme.surfaceShape(.card)
        let imageShape = theme.surfaceShape(.control)
        Button {
            send(.input(.switcher(.acted(.activate(candidate.target), from: .panel(session)))))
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
        }.buttonStyle(.plain).disabled(candidate.activation == nil).help(label).accessibilityLabel(Text(verbatim: label)).accessibilityValue(summary).accessibilityAddTraits(trait).accessibilityActions {
            SwitcherActions(candidate: candidate, session: session, send: send)
        }.contextMenu { SwitcherActions(candidate: candidate, session: session, send: send) }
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
        Group {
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
                }
            }
        }.onChange(of: candidate.target, initial: true) { icon = candidate.applicationIcon }
    }
}

private struct SwitcherActions: View {
    let candidate: SwitcherCandidate
    var showsKeys = false
    let session: UInt64
    let send: @Sendable (DesktopEvent) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        ForEach(candidate.windowActions, id: \.self) { action in
            let (title, shortcut, role) = action.presentation
            Button(role: role) {
                send(.input(.switcher(.acted(.perform(action, on: candidate.target), from: .panel(session)))))
            } label: {
                HStack(spacing: theme.spacing.xxs) {
                    Text(title)
                    (showsKeys ? shortcut : nil).map { shortcut in Text(verbatim: shortcut.modifiers.modifiers.symbols + shortcut.key.character.uppercased()) }?.foregroundStyle(theme.colors.secondary)
                        .accessibilityHidden(true)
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

extension SystemWindowCommand {
    fileprivate var presentation: (title: LocalizedStringResource, shortcut: KeyboardShortcut?, role: ButtonRole?) {
        let name: LocalizedStringResource =
            switch self {
            case .close: LocalizedStringResource("Close", bundle: .module)
            case .minimize: LocalizedStringResource("Minimize", bundle: .module)
            case .unminimize: LocalizedStringResource("Unminimize Window", bundle: .module)
            case .minimizeOthers: LocalizedStringResource("Minimize Others", bundle: .module)
            case .fullscreen: LocalizedStringResource("Fullscreen", bundle: .module)
            case .hide: LocalizedStringResource("Hide App", bundle: .module)
            case .quit: LocalizedStringResource("Quit App", bundle: .module)
            }
        let shortcut = switcherShortcut.map { binding in KeyboardShortcut(KeyEquivalent(binding.key), modifiers: EventModifiers(binding.modifiers)) }
        return (name, shortcut, self == .quit ? .destructive : nil)
    }
}

extension SwitcherProfile { fileprivate var digit: KeyEquivalent? { (0...9).contains(slot) ? String(slot).first.map { digit in KeyEquivalent(digit) } : nil } }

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
