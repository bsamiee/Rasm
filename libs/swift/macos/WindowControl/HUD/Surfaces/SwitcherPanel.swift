internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Interface
internal import Keyboard
internal import Observation
internal import OrderedCollections
internal import Privacy
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension SystemWindowCommand {
    fileprivate var presentation: (title: LocalizedStringKey, shortcut: KeyboardShortcut, role: ButtonRole?) {
        let name: LocalizedStringKey =
            switch self {
            case .close: "Close"
            case .minimize: "Minimize"
            case .minimizeOthers: "Minimize Others"
            case .fullscreen: "Fullscreen"
            case .hide: "Hide App"
            case .quit: "Quit App"
            }
        let binding = switcherShortcut
        let flags = EventModifiers(
            binding.modifiers.map { modifier in
                switch modifier {
                case .command: .command
                case .control: .control
                case .option: .option
                case .shift: .shift
                case .function: []
                }
            })
        let shortcut = KeyboardShortcut(KeyEquivalent(binding.key), modifiers: flags)
        return (name, shortcut, self == .quit ? .destructive : nil)
    }
}

extension SwitcherProfile { fileprivate var digit: KeyEquivalent? { (0...9).contains(slot) ? String(slot).first.map { digit in KeyEquivalent(digit) } : nil } }

extension SwitcherCandidate {
    fileprivate var label: String { title.isEmpty ? appName : title }
    fileprivate var subtitle: String? { title.isEmpty || title == appName ? nil : appName }

    fileprivate var windowActions: [SystemWindowCommand] {
        switch self {
        case .application: [.hide, .quit]
        case .window: SystemWindowCommand.allCases
        }
    }

    @MainActor fileprivate var applicationIcon: NSImage? {
        let running = NSRunningApplication(processIdentifier: pid)
        return switch self {
        case .window where bundleID.isEmpty || running?.bundleIdentifier == bundleID: running?.icon
        case .application(let app) where app.launchDate == nil || running?.launchDate == app.launchDate: running?.icon
        case .window, .application: nil
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SwitcherConfiguration: Codable, Equatable, Sendable {
    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var imageAspect: CGFloat = 16 / 10
        public var tileWidthMultiplier: CGFloat = 12
        public var previewMaxPixelDimension: CGFloat = 2_048
        public var tileMaxPixelDimension: CGFloat = 512
        public var maximumCachedTiles = 32
        public var maximumCacheBytes = 32 * 1_024 * 1_024
        public var selectedBorderWidthMultiplier: CGFloat = 2

        public init() {}
    }

    public var imageAspect = Defaults.standard.imageAspect
    public var tileWidthMultiplier = Defaults.standard.tileWidthMultiplier
    public var previewMaxPixelDimension = Defaults.standard.previewMaxPixelDimension
    public var tileMaxPixelDimension = Defaults.standard.tileMaxPixelDimension
    public var maximumCachedTiles = Defaults.standard.maximumCachedTiles
    public var maximumCacheBytes = Defaults.standard.maximumCacheBytes
    public var selectedBorderWidthMultiplier = Defaults.standard.selectedBorderWidthMultiplier

    public init() {}

    mutating func clamp() {
        imageAspect = imageAspect.isFinite && imageAspect > 0 ? imageAspect : Defaults.standard.imageAspect
        tileWidthMultiplier = tileWidthMultiplier.isFinite && tileWidthMultiplier > 0 ? tileWidthMultiplier : Defaults.standard.tileWidthMultiplier
        previewMaxPixelDimension = previewMaxPixelDimension.isFinite ? max(1, previewMaxPixelDimension) : Defaults.standard.previewMaxPixelDimension
        tileMaxPixelDimension = tileMaxPixelDimension.isFinite ? max(1, tileMaxPixelDimension) : Defaults.standard.tileMaxPixelDimension
        maximumCachedTiles = max(1, maximumCachedTiles)
        maximumCacheBytes = max(1_024, maximumCacheBytes)
        selectedBorderWidthMultiplier = selectedBorderWidthMultiplier.isFinite ? max(1, selectedBorderWidthMultiplier) : Defaults.standard.selectedBorderWidthMultiplier
    }
}

private struct SwitcherTileLayout {
    let columns: Int
    let width: CGFloat
    let imageSize: CGSize

    static func naturalTileWidth(in theme: Theme, configuration: SwitcherConfiguration) -> CGFloat {
        configuration.tileWidthMultiplier * Typography.Role.callout.defaultPointSize * CGFloat(theme.typography.scale?.rawValue ?? 1) + 2 * theme.spacing.sm
    }

    init(size: CGSize, columns requested: Int, theme: Theme, configuration: SwitcherConfiguration) {
        let gap = theme.spacing.item
        let minimum = Self.naturalTileWidth(in: theme, configuration: configuration)
        let fitting = Int(exactly: ((size.width + gap) / (minimum + gap)).rounded(.down)) ?? 1
        columns = max(1, min(requested, fitting))
        width = max(0, (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns))
        let imageWidth = max(0, width - 2 * theme.spacing.sm)
        imageSize = CGSize(width: imageWidth, height: min(size.height / 3, imageWidth / configuration.imageAspect))
    }
}

private struct SwitcherThumbnail: Hashable, Sendable {
    enum Quality: CaseIterable, Sendable {
        case preview
        case tile

        func largestPixelDimension(in configuration: SwitcherConfiguration) -> CGFloat {
            switch self {
            case .preview: configuration.previewMaxPixelDimension
            case .tile: configuration.tileMaxPixelDimension
            }
        }
    }

    struct Source: Hashable, Sendable {
        let target: SwitcherCandidate.Target
        let id: WindowSnapshot.ID
        let ownerPID: pid_t
        let displayID: DisplayFrame.ID
        let space: UInt64
        let bounds: CGRect
        let scale: CGFloat
        let title: String
        let tabGroup: String?

        init(_ window: WindowSnapshot, scale: CGFloat) {
            (target, id, ownerPID, displayID, space) = (SwitcherCandidate.window(window).target, window.id, window.pid, window.displayID, window.spaceID.rawValue)
            (bounds, self.scale, title, tabGroup) = (window.frame, scale, window.title, window.tabGroupID)
        }
    }

    let source: Source
    let isVisible: Bool
    let longestSide: Int
    let quality: Quality

    init?(source: Source, isVisible: Bool, box: CGSize, at displayScale: CGFloat, quality: Quality, configuration: SwitcherConfiguration) {
        let fit = min(box.width / source.bounds.width, box.height / source.bounds.height)
        let dimension = max(source.bounds.width, source.bounds.height) * fit * displayScale
        switch dimension {
        case let pixels where pixels.isFinite && pixels > 0 && !source.bounds.isEmpty:
            longestSide = Int(min(quality.largestPixelDimension(in: configuration), pixels.rounded(.up)))
            (self.source, self.isVisible, self.quality) = (source, isVisible, quality)
        default: return nil
        }
    }

    func accepts(_ image: CGImage, bounds: CGRect, children: [CGWindowID]) -> Bool {
        let tolerance = 1 / max(1, source.scale)
        let containsWindow = bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(source.bounds)
        let expectedBounds = !children.isEmpty || source.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(bounds)
        let expected = fittedPixelSize(for: bounds, at: source.scale, longestSide: longestSide)
        return !bounds.isEmpty && containsWindow && expectedBounds && abs(image.width - expected.width) <= 1 && abs(image.height - expected.height) <= 1
    }
}

private struct SwitcherThumbnailDemand: Equatable {
    let session: UInt64
    let sources: Set<SwitcherThumbnail.Source>
    let requests: [SwitcherThumbnail]
    let maximumTiles: Int
    let maximumBytes: Int
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class SwitcherThumbnails {
    enum Outcome: Sendable {
        case captured(CGImage)
        case noFrame
        case noPermission
    }

    private var images: OrderedDictionary<SwitcherThumbnail, CGImage> = [:]
    private var unavailable: Set<SwitcherThumbnail> = []
    private var accessDenied = false

    @ObservationIgnored private var demand: SwitcherThumbnailDemand?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var pending: (CaptureService, [SwitcherThumbnail])?
    @ObservationIgnored private var runner: Task<Void, Never>?

    func update(_ next: SwitcherThumbnailDemand, using capture: CaptureService) async {
        switch next.requests.first {
        case .some where Permission.screenCapture.status() == .notDetermined: _ = await Permission.request([.screenCapture])
        default: ()
        }
        switch demand {
        case _ where Task.isCancelled: ()
        case next: ()
        case let previous:
            demand = next
            generation &+= 1
            runner?.cancel()
            unavailable = []
            accessDenied = !next.requests.isEmpty && Permission.screenCapture.status() != .granted
            images = previous?.session == next.session && !accessDenied ? images.filter { request, _ in request.quality == .tile && next.sources.contains(request.source) } : [:]
            let mustRefresh = Set(previous?.requests.map(\.source) ?? [])
            let previousRequests = Set(previous?.requests ?? [])
            let requests = next.requests.filter { request in images[request] == nil || (mustRefresh.contains(request.source) && !previousRequests.contains(request)) }
            pending = accessDenied || requests.isEmpty ? nil : (capture, requests)
            start()
        }
    }

    func reset(session: UInt64) {
        switch demand?.session {
        case session:
            demand = nil
            generation &+= 1
            pending = nil
            images = [:]
            unavailable = []
            accessDenied = false
            runner?.cancel()
        default: ()
        }
    }

    func frame(for request: SwitcherThumbnail) -> Outcome? {
        accessDenied
            ? .noPermission
            : images[request].map(Outcome.captured) ?? images.reversed().first { prior, _ in prior.quality == .tile && prior.source == request.source }.map { entry in Outcome.captured(entry.value) }
                ?? (unavailable.contains(request) ? .noFrame : nil)
    }

    private func start() {
        switch (runner, pending) {
        case (nil, (let capture, let requests)?):
            pending = nil
            let generation = generation
            runner = Task { [weak self] in
                let catalog = await capture.catalog()
                await withDiscardingTaskGroup { group in
                    SwitcherThumbnail.Quality.allCases.forEach { quality in
                        let queue = requests.filter { request in request.quality == quality }
                        _ = group.addTaskUnlessCancelled(priority: quality == .preview ? .userInitiated : .utility) { [weak self] in
                            await queue.async.prefix(while: { _ in !Task.isCancelled }).forEach { request in
                                let captured = await Result { () async throws(WindowServerError) in
                                    try await capture.captureWindow(
                                        request.source.id.rawValue, scale: request.source.scale, longestSide: request.longestSide, catalog: catalog, ownerPID: request.source.ownerPID)
                                }
                                let outcome: Outcome =
                                    switch captured {
                                    case .success(let frame) where request.accepts(frame.image, bounds: frame.bounds, children: frame.children): .captured(frame.image)
                                    case .failure(let error):
                                        switch error.reason {
                                        case .privacy: .noPermission
                                        default: CGPreflightScreenCaptureAccess() ? .noFrame : .noPermission
                                        }
                                    case .success: .noFrame
                                    }
                                await (Task.isCancelled ? nil : self)?.publish(outcome, for: request, generation: generation)
                            }
                        }
                    }
                }
                self?.runner = nil
                self?.start()
            }
        default: ()
        }
    }

    private func publish(_ outcome: Outcome, for request: SwitcherThumbnail, generation: UInt64) {
        let maximumTiles = demand?.maximumTiles ?? SwitcherConfiguration.Defaults.standard.maximumCachedTiles
        let maximumBytes = demand?.maximumBytes ?? SwitcherConfiguration.Defaults.standard.maximumCacheBytes
        switch (generation == self.generation && !accessDenied, outcome) {
        case (true, .noPermission):
            accessDenied = true
            images = [:]
            unavailable = []
            runner?.cancel()
        case (true, .captured(let image)) where image.bytesPerRow <= maximumBytes / max(1, image.height):
            images[request] = nil
            images[request] = image
            let newest = images.reversed()
            let prioritized = chain(newest.lazy.filter { key, _ in key.quality == .preview }, newest.lazy.filter { key, _ in key.quality == .tile }).prefix(2 * maximumTiles + 1)
            let costs = prioritized.reductions(0) { total, entry in total + entry.value.bytesPerRow * entry.value.height }.dropFirst()
            let retained = zip(prioritized, costs).prefix { _, cost in cost <= maximumBytes }.map(\.0)
            images = OrderedDictionary(uniqueKeysWithValues: retained.reversed())
        case (true, .noFrame), (true, .captured): unavailable.insert(request)
        case (false, _): ()
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct SwitcherPanelView: View {
    private enum FocusField: Hashable {
        case selection
        case search
    }

    static func preferredSize(in available: CGSize, columns: Int, configuration: SwitcherConfiguration = SwitcherConfiguration()) -> CGSize {
        let theme = Theme.default
        let spacing = theme.spacing
        let tile = SwitcherTileLayout.naturalTileWidth(in: theme, configuration: configuration)
        let fitting = floor((available.width - 2 * spacing.contentPadding + spacing.item) / (tile + spacing.item))
        let availableColumns = available.width > 0 ? Int(exactly: fitting) ?? 1 : DesktopPolicy.standard.switcherColumns
        let naturalColumns = max(1, min(columns, availableColumns))
        let naturalWidth = tile * CGFloat(naturalColumns) + spacing.item * CGFloat(naturalColumns - 1) + 2 * spacing.contentPadding
        let width = available.width > 0 ? min(available.width, naturalWidth) : naturalWidth
        let controls = Typography.Role.body.defaultPointSize + 2 * Typography.Role.caption.defaultPointSize + 2 * spacing.sm
        let imageHeight = tile / configuration.imageAspect
        let height = imageHeight + min(3 * imageHeight, width / (2 * configuration.imageAspect)) + controls + 5 * spacing.section
        return CGSize(width: width, height: available.height > 0 ? min(available.height, height) : height)
    }

    static var profile: PanelProfile {
        var profile = PanelProfile.popover
        (profile.level, profile.chrome) = (.floating, PanelProfile.launcher.chrome)
        return profile
    }

    let state: SwitcherState
    let policy: DesktopPolicy
    var configuration = SwitcherConfiguration()
    let capture: CaptureService
    let send: @Sendable (DesktopEvent) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.windowState) private var window
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var field: FocusField?
    @State private var hovered: SwitcherCandidate.Target?
    @State private var visible: Set<SwitcherCandidate.Target> = []
    @State private var previewSize = CGSize.zero
    @State private var edit: (session: UInt64, text: String, submit: Bool)?
    @State private var thumbnails = SwitcherThumbnails()
    @State private var scroll = ScrollPosition(idType: SwitcherCandidate.Target.self)

    private var selected: SwitcherCandidate? { state.selectedCandidate }
    private var defaultField: FocusField { state.input.focus == .search ? .search : .selection }
    private var profiles: [SwitcherProfile] { Array(policy.switcherProfiles.uniqued(on: \.slot)) }
    private var capturesAreVisible: Bool { window.isVisible && !window.isOccluded }
    private var isComposing: Bool { (NSApplication.shared.window(withWindowNumber: window.windowNumber)?.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true }
    private var query: Binding<String> {
        Binding(
            get: { edit.flatMap { draft in draft.session == state.id ? draft.text : nil } ?? state.query },
            set: { text in
                edit = (state.id, text, false)
                dispatch(.query(text))
            })
    }

    var body: some View {
        GeometryReader { geometry in
            let items = state.items
            let preview = items.first { candidate in candidate.target == hovered } ?? selected
            let content = CGSize(width: max(0, geometry.size.width - 2 * theme.spacing.contentPadding), height: max(0, geometry.size.height - 2 * theme.spacing.contentPadding))
            let layout = SwitcherTileLayout(size: content, columns: policy.switcherColumns, theme: theme, configuration: configuration)
            let screenScales = Dictionary(NSScreen.screens.compactMap { screen in screen.cgDirectDisplayID.map { display in (display, screen.backingScaleFactor) } }, uniquingKeysWith: max)
            let sources = Dictionary(
                uniqueKeysWithValues: items.compactMap { candidate in
                    candidate.window.map { snapshot in
                        let scale = screenScales[snapshot.displayID.rawValue] ?? window.backingScaleFactor
                        return (candidate.target, SwitcherThumbnail.Source(snapshot, scale: scale))
                    }
                })
            let requests = demand(from: items, preview: preview, layout: layout, sources: sources)
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                search
                profileBar
                previewPane(preview, request: preview.flatMap { candidate in request(candidate, from: sources, in: previewSize, quality: .preview) })
                roster(items, layout: layout, sources: sources)
                footer(count: items.count)
            }.padding(theme.spacing.contentPadding).frame(maxWidth: .infinity, maxHeight: .infinity).defaultFocus($field, defaultField).onChange(of: state.input, initial: true) { _, _ in
                field = defaultField
            }.onChange(of: layout.columns, initial: true) { _, columns in
                switch columns {
                case state.columns: ()
                default: dispatch(.columns(columns))
                }
            }.onChange(of: state.id) { _, _ in edit = nil }.onChange(of: state.query) { _, text in
                switch edit {
                case let draft? where draft.session == state.id && draft.text == text:
                    edit = nil
                    switch draft.submit ? selected : nil {
                    case let candidate?: dispatch(.activate(candidate.target))
                    case nil: ()
                    }
                default: ()
                }
            }.onChange(of: field) { _, focused in
                switch (focused, state.input.hold) {
                case (.search?, .some): dispatch(.search)
                default: ()
                }
            }.onChange(of: selected?.target) { _, _ in hovered = nil }.onChange(of: state.profile.slot) { _, _ in hovered = nil }.onChange(of: items.map(\.target)) { _, offered in
                hovered = hovered.flatMap { target in offered.contains(target) ? target : nil }
            }.task(id: requests) { await thumbnails.update(requests, using: capture) }.onDisappear { thumbnails.reset(session: state.id) }.accessibilityAction(.escape) { dispatch(.cancel) }
        }
    }

    private var search: some View {
        let shape = theme.surfaceShape(.control)
        return HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            TextField("Filter windows", text: query).textFieldStyle(.plain).focused($field, equals: .search).onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                switch (press.modifiers.isEmpty && !isComposing && selected != nil, press.key) {
                case (true, .upArrow):
                    dispatch(.navigate(.up))
                    return .handled
                case (true, .downArrow):
                    dispatch(.navigate(.down))
                    return .handled
                default: return .ignored
                }
            }.onSubmit {
                switch (isComposing, edit, selected) {
                case (true, _, _): ()
                case (false, let draft?, _) where draft.session == state.id && draft.text != state.query: edit = (draft.session, draft.text, true)
                case (false, _, let candidate?): dispatch(.activate(candidate.target))
                case (false, _, nil): ()
                }
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).background(theme.colors.surface, in: shape).hairlineBorder(
            field == .search ? theme.colors.accent : theme.colors.borderSubtle, in: shape
        ).foregroundStyle(theme.colors.primary)
    }

    private var profileBar: some View {
        ScrollViewReader { position in
            ScrollView(.horizontal) {
                HStack(spacing: theme.spacing.xs) {
                    ForEach(profiles, id: \.slot) { profile in
                        let isCurrent = profile.slot == state.profile.slot
                        Button {
                            dispatch(.profile(profile.slot))
                        } label: {
                            Text(verbatim: profile.title).font(theme.typography.caption.weight(.medium)).foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary).padding(
                                .horizontal, theme.spacing.sm
                            ).padding(.vertical, theme.spacing.xs).background(isCurrent ? theme.colors[.selected] : theme.colors.surface, in: .capsule).hairlineBorder(
                                isCurrent ? theme.colors.accent : theme.colors.borderSubtle, in: Capsule())
                        }.buttonStyle(.plain).id(profile.slot).accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
            }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).fixedSize(horizontal: false, vertical: true).accessibilityLabel("Window filters").onChange(
                of: state.profile.slot, initial: true
            ) { _, slot in position.scrollTo(slot) }
        }
    }

    private func previewPane(_ candidate: SwitcherCandidate?, request: SwitcherThumbnail?) -> some View {
        let outcome = request.flatMap(thumbnails.frame(for:))
        let shape = theme.surfaceShape(.panel)
        let empty: LocalizedStringKey = state.query.isEmpty ? "No windows" : "No matching windows"
        return shape.fill(theme.colors.surface).overlay {
            switch candidate {
            case let candidate?: thumbnail(candidate, outcome: outcome, quality: .preview)
            case nil: ContentUnavailableView(empty, systemImage: state.query.isEmpty ? "macwindow" : "magnifyingglass")
            }
        }.clipShape(shape).hairlineBorder(theme.colors.borderSubtle, in: shape).onGeometryChange(for: CGSize.self, of: \.size) { size in previewSize = size }.layoutPriority(-1).accessibilityElement(
            children: .ignore
        ).accessibilityLabel(candidate.map { item in Text("Preview of \(item.label)") } ?? Text(empty)).accessibilityValue(status(outcome) ?? Text("")).allowsHitTesting(false)
    }

    private func roster(_ items: [SwitcherCandidate], layout: SwitcherTileLayout, sources: [SwitcherCandidate.Target: SwitcherThumbnail.Source]) -> some View {
        let counts = state.groupCounts
        return ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: theme.spacing.item) {
                ForEach(items, id: \.target) { candidate in
                    let request = request(candidate, from: sources, in: layout.imageSize, quality: .tile)
                    tile(candidate, count: counts[candidate.id], layout: layout, outcome: request.flatMap(thumbnails.frame(for:)))
                }
            }.scrollTargetLayout()
        }.scrollPosition($scroll).onScrollTargetVisibilityChange(idType: SwitcherCandidate.Target.self) { visible = Set($0) }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).fixedSize(
            horizontal: false, vertical: true
        ).focusable(!items.isEmpty).focusEffectDisabled().focused($field, equals: .selection).accessibilityLabel("Window results").onChange(of: selected?.target, initial: true) { _, target in
            switch target {
            case let item?: scroll.scrollTo(id: item, anchor: .center)
            case nil: ()
            }
        }.onKeyPress(phases: [.down, .repeat], action: handleNavigation)
    }

    private func tile(_ candidate: SwitcherCandidate, count: Int?, layout: SwitcherTileLayout, outcome: SwitcherThumbnails.Outcome?) -> some View {
        let isSelected = candidate.target == selected?.target
        let isHovered = candidate.target == hovered
        let space = candidate.window.flatMap { snapshot in snapshot.spaceID.rawValue == 0 ? nil : snapshot.spaceID.rawValue }
        let badgeValues = [
            candidate.subtitle.map { name in Text(verbatim: name) }, space.map { space in Text("Space \(space)") },
            count.flatMap { count in count > 1 ? Text("^[\(count) window](inflect: true)") : nil }, candidate.isMinimized ? Text("Minimized") : nil, candidate.isHidden ? Text("Hidden") : nil
        ].compactMap(\.self)
        let accessibilityValue = badgeValues.dropFirst().reduce(badgeValues.first ?? Text("")) { text, value in Text("\(text), \(value)") }
        let shape = theme.surfaceShape(.card)
        let imageShape = theme.surfaceShape(.control)
        return Button {
            dispatch(.activate(candidate.target))
        } label: {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                imageShape.fill(theme.colors.surface).overlay { thumbnail(candidate, outcome: outcome, quality: .tile) }.frame(width: layout.imageSize.width, height: layout.imageSize.height)
                    .clipShape(imageShape).overlay(alignment: .topTrailing) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: theme.spacing.xxs) {
                                space.map { space in badge(Text(verbatim: "S\(space)")) }
                                count.flatMap { count in count > 1 ? badge(Text(verbatim: "×\(count)")) : nil }
                            }
                            EmptyView()
                        }.padding(theme.spacing.xs)
                    }.accessibilityHidden(true)
                HStack(spacing: theme.spacing.xs) {
                    VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                        Text(verbatim: candidate.label).font(theme.typography.callout.weight(.medium)).foregroundStyle(theme.colors.primary)
                        Text(verbatim: candidate.subtitle ?? "").font(theme.typography.caption2).foregroundStyle(theme.colors.secondary)
                    }.lineLimit(1, reservesSpace: true)
                    Spacer(minLength: 0)
                    switch (candidate.isMinimized, candidate.isHidden) {
                    case (true, _), (false, true):
                        Image(systemName: candidate.isMinimized ? "minus.circle" : "eye.slash").font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                    case (false, false): EmptyView()
                    }
                }
            }.padding(theme.spacing.sm).frame(width: layout.width).background(isSelected ? theme.colors[.selected] : (isHovered ? theme.colors[.hover] : theme.colors.surface), in: shape)
                .hairlineBorder(isSelected ? theme.colors.accent : theme.colors.borderSubtle, in: shape, widthMultiplier: isSelected ? configuration.selectedBorderWidthMultiplier : 1).contentShape(
                    shape)
        }.buttonStyle(.plain).help(candidate.label).accessibilityLabel(Text(verbatim: candidate.label)).accessibilityValue(accessibilityValue).accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityActions { actions(on: candidate) }.contextMenu { actions(on: candidate) }.onHoverIntent(dwell: .asymmetric) { entered in
                hovered = entered ? candidate.target : hovered.flatMap { target in target == candidate.target ? nil : target }
            }
    }

    private func badge(_ title: Text) -> some View {
        title.font(theme.typography.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(theme.colors.primary).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs)
            .background(theme.colors.overlay, in: .capsule)
    }

    @ViewBuilder private func thumbnail(_ candidate: SwitcherCandidate, outcome: SwitcherThumbnails.Outcome?, quality: SwitcherThumbnail.Quality) -> some View {
        switch outcome {
        case .captured(let image): Image(decorative: image, scale: 1).resizable().scaledToFit()
        case .noPermission, .noFrame, nil:
            let icon = candidate.applicationIcon
            VStack(spacing: theme.spacing.xs) {
                switch icon {
                case let icon?: Image(nsImage: icon).resizable().scaledToFit().frame(width: theme.spacing.xxl, height: theme.spacing.xxl).accessibilityHidden(true)
                case nil:
                    Image(systemName: candidate.window == nil ? "app" : "macwindow").font(quality == .preview ? theme.typography.largeTitle : theme.typography.title2).foregroundStyle(
                        theme.colors.secondary
                    ).accessibilityHidden(true)
                }
                (quality == .preview ? status(outcome) : nil)?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }
        }
    }

    private func status(_ outcome: SwitcherThumbnails.Outcome?) -> Text? {
        switch outcome {
        case .noPermission: Text("Screen recording access required")
        case .noFrame: Text("Preview unavailable")
        case .captured, nil: nil
        }
    }

    private func footer(count: Int) -> some View {
        HStack(spacing: theme.spacing.item) {
            selected.map { candidate in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.item) { actions(on: candidate, showKeys: true) }.buttonStyle(.borderless).fixedSize()
                    Menu {
                        actions(on: candidate)
                    } label: {
                        Label("Window actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    }.menuStyle(.button).buttonStyle(.borderless)
                }
            }
            Spacer(minLength: 0)
            Text("^[\(count) result](inflect: true)").fixedSize().monospacedDigit().foregroundStyle(theme.colors.secondary)
        }.font(theme.typography.caption)
    }

    private func actions(on candidate: SwitcherCandidate, showKeys: Bool = false) -> some View {
        ForEach(candidate.windowActions, id: \.self) { action in
            let (title, shortcut, role) = action.presentation
            let glyphs = zip([EventModifiers.control, .option, .shift, .command], "⌃⌥⇧⌘").filter { flag, _ in shortcut.modifiers.contains(flag) }.map { _, glyph in String(glyph) }.joined()
            Button(role: role) {
                dispatch(.perform(action, on: candidate.target))
            } label: {
                HStack(spacing: theme.spacing.xxs) {
                    Text(title)
                    (showKeys ? Text(verbatim: glyphs + shortcut.key.character.uppercased()) : nil)?.foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                }
            }
        }
    }

    private func dispatch(_ action: SwitcherInteraction) { send(.switcherInteraction(session: state.id, action: action)) }

    private func handleNavigation(_ press: KeyPress) -> KeyPress.Result {
        let action: SwitcherInteraction? =
            switch (press.modifiers.isEmpty, press.key) {
            case (true, .leftArrow): .navigate(layoutDirection == .leftToRight ? .left : .right)
            case (true, .rightArrow): .navigate(layoutDirection == .leftToRight ? .right : .left)
            case (true, .upArrow): .navigate(.up)
            case (true, .downArrow): .navigate(.down)
            case (true, .home): .navigate(.first)
            case (true, .end): .navigate(.last)
            case (true, .return) where press.phase == .down, (true, .space) where press.phase == .down: selected.map { candidate in .activate(candidate.target) }
            case (true, KeyEquivalent("/")) where press.phase == .down: .search
            case (true, _) where press.phase == .down: profiles.first { profile in profile.digit == press.key }.map { profile in .profile(profile.slot) }
            case (false, _) where press.phase == .down && state.input.hold == nil:
                selected.flatMap { candidate in
                    candidate.windowActions.first { action in
                        let shortcut = action.presentation.shortcut
                        return shortcut.key == press.key && shortcut.modifiers == press.modifiers
                    }.map { action in .perform(action, on: candidate.target) }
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

    private func demand(
        from items: [SwitcherCandidate], preview: SwitcherCandidate?, layout: SwitcherTileLayout, sources: [SwitcherCandidate.Target: SwitcherThumbnail.Source]
    ) -> SwitcherThumbnailDemand {
        let maximumTiles = configuration.maximumCachedTiles
        let neighbors = min(layout.columns, maximumTiles)
        let vicinity = items.dropFirst(max(0, state.selectedIndex - neighbors)).prefix(2 * neighbors + 1)
        let priority = chain([preview, selected].compactMap(\.self), chain(items.lazy.filter { candidate in visible.contains(candidate.target) }, vicinity)).uniqued(on: \.target)
        let immediate = preview.flatMap { candidate in request(candidate, from: sources, in: previewSize, quality: .preview) }.map { [$0] } ?? []
        let tiles = priority.lazy.compactMap { candidate in request(candidate, from: sources, in: layout.imageSize, quality: .tile) }.prefix(maximumTiles)
        return SwitcherThumbnailDemand(
            session: state.id, sources: Set(sources.values), requests: capturesAreVisible ? immediate + tiles : [], maximumTiles: maximumTiles, maximumBytes: configuration.maximumCacheBytes)
    }

    private func request(_ candidate: SwitcherCandidate, from sources: [SwitcherCandidate.Target: SwitcherThumbnail.Source], in box: CGSize, quality: SwitcherThumbnail.Quality) -> SwitcherThumbnail? {
        sources[candidate.target].flatMap { source in
            SwitcherThumbnail(source: source, isVisible: candidate.window?.isVisible == true, box: box, at: window.backingScaleFactor, quality: quality, configuration: configuration)
        }
    }
}
