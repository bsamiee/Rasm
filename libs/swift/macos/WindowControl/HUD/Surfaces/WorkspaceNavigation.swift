internal import Algorithms
internal import AppKit
public import Color
public import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
internal import Interface
internal import OverlayLayout
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct StripEdgePeek: Hashable, Sendable {
    let column: UUID
    let index: Int
    let edge: DisplayDirection
}

public struct WorkspaceNavigationConfiguration: Codable, Equatable, Sendable {
    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var peekSize: CGFloat = 1
        public var marginRatio: CGFloat = 0.08
        public var hitOutset: CGFloat = 6
        public var hdrBoost: Float = 0.15

        public init() {}
    }

    public var tabHeight: CGFloat?
    public var peekSize: CGFloat
    public var marginRatio: CGFloat
    public var hitOutset: CGFloat
    public var indicatorColor: PerceptualColor?
    public var rimColor: PerceptualColor?
    public var hdrBoost: Float

    public init(
        tabHeight: CGFloat? = nil, peekSize: CGFloat = Defaults.standard.peekSize, marginRatio: CGFloat = Defaults.standard.marginRatio, hitOutset: CGFloat = Defaults.standard.hitOutset,
        indicatorColor: PerceptualColor? = nil, rimColor: PerceptualColor? = nil, hdrBoost: Float = Defaults.standard.hdrBoost
    ) {
        self.tabHeight = tabHeight
        self.peekSize = peekSize
        self.marginRatio = marginRatio
        self.hitOutset = hitOutset
        self.indicatorColor = indicatorColor
        self.rimColor = rimColor
        self.hdrBoost = hdrBoost
    }

    var clamped: Self {
        Self(
            tabHeight: tabHeight.map { max(0, $0) }, peekSize: max(0, peekSize), marginRatio: min(max(marginRatio, 0), 0.5), hitOutset: max(0, hitOutset), indicatorColor: indicatorColor,
            rimColor: rimColor, hdrBoost: max(0, hdrBoost))
    }

    func band(along edge: DisplayDirection, of size: CGSize, highlighted: Bool = false) -> CGRect {
        let width = min(peekSize + (highlighted ? hitOutset : 0), size[keyPath: edge.axis.lanes.length])
        let strip = CGRect(origin: .zero, size: size).divided(atDistance: width, from: edge.rectEdge).slice
        let inset = size[keyPath: edge.axis.opposite.lanes.length] * marginRatio
        return strip.insetBy(dx: inset * CGFloat(abs(edge.step.dy)), dy: inset * CGFloat(abs(edge.step.dx)))
    }

    func hitBand(along edge: DisplayDirection, of size: CGSize) -> CGRect { band(along: edge, of: size).insetBy(dx: -hitOutset, dy: -hitOutset).intersection(CGRect(origin: .zero, size: size)) }
}

struct WorkspaceNavigation: Equatable, Sendable {
    struct Tabs: Equatable, Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case layout(WindowSnapshot.ID)
            case zone(ZoneSlotKey)
        }

        let id: ID
        let active: WindowSnapshot
        let members: [WindowSnapshot]
        let region: CGRect
    }

    let workspace: LogicalWorkspaceKey
    let workspaces: [LogicalWorkspaceKey]
    let display: DisplayFrame
    let peeks: [StripEdgePeek]
    let tabs: [Tabs]

    init?(_ key: LogicalWorkspaceKey, in desktop: DesktopState) {
        switch desktop.projection(for: key) {
        case let shown? where desktop.isWorkspaceVisible(key):
            workspace = key
            workspaces = desktop.workspaceKeys.filter { $0.surface == key.surface }.sorted { lhs, rhs in lhs.slot < rhs.slot }
            display = shown.display
            let settings = desktop.settings.overlays.navigation
            peeks = settings.peekSize > 0 && settings.marginRatio < 0.5 ? shown.strip?.edgePeeks(in: shown.bounds, gap: desktop.policy.padding.windowGap, parked: shown.offscreen) ?? [] : []
            let order = shown.strip?.columns.flatMap(\.members) ?? shown.tree?.windowIDs ?? []
            let tiled = Dictionary(grouping: order) { shown.backgroundTabs[$0] ?? $0 }.compactMap { owner, ids -> Tabs? in
                let members = ids.compactMap { desktop.windows[$0] }
                return switch (members.first, desktop.windows[owner], shown.frames[owner]) {
                case (let first?, let active?, let region?) where members.count > 1: Tabs(id: .layout(first.id), active: active, members: members, region: region)
                default: nil
                }
            }
            let zoned = desktop.zoneTabs.compactMap { slot, group -> Tabs? in
                let members = group.windowIDs.compactMap { id in shown.floatingFrames[id].flatMap { _ in desktop.windows[id] } }
                let active = members.first { $0.id == group.activeWindowID } ?? members.first
                return switch (active, active.flatMap { shown.floatingFrames[$0.id] }) {
                case (let active?, let region?) where slot.surface == key.surface && members.count > 1: Tabs(id: .zone(slot), active: active, members: members, region: region)
                default: nil
                }
            }
            tabs =
                settings.tabHeight == 0
                ? []
                : (tiled + zoned).sorted { lhs, rhs in
                    switch (lhs.id, rhs.id) {
                    case (.layout(let left), .layout(let right)): left < right
                    case (.zone(let left), .zone(let right)): left.zoneIndex < right.zoneIndex
                    case (.layout, .zone): true
                    case (.zone, .layout): false
                    }
                }
            switch (peeks.isEmpty, tabs.isEmpty, workspaces.count) {
            case (true, true, ...1): return nil
            default: ()
            }
        default: return nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class WorkspaceNavigationController {
    private let send: @MainActor (DesktopEvent) -> Void
    private let panel: SurfacePanel<WorkspaceNavigationView?>
    private static let tabHeight = NSSegmentedControl(labels: [""], trackingMode: .selectOne, target: nil, action: nil).fittingSize.height

    var isVisible: Bool { panel.isPresented }

    init(
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() }, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live, send: @escaping @MainActor (DesktopEvent) -> Void
    ) {
        self.send = send
        var profile = PanelProfile.hudOverlay(interactive: true)
        profile.allowsKeyWindow = true
        profile.takesKeyOnPresentation = false
        profile.collectionPolicy = profile.collectionPolicy.subtracting(.ignoresCycle).union(.participatesInCycle)
        panel = SurfacePanel(profile: profile, makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { WorkspaceNavigationView?.none }
    }

    func show(_ navigation: WorkspaceNavigation, configuration: WorkspaceNavigationConfiguration, accent: AdaptiveColor?) {
        let display = navigation.display.bounds
        let usable = navigation.display.usableBounds
        let height = configuration.tabHeight ?? Self.tabHeight
        let tabs: [WorkspaceNavigationView.Tab] =
            height > 0
            ? navigation.tabs.compactMap { group in
                let region = group.region.intersection(usable)
                return region.isFiniteNonEmpty
                    ? WorkspaceNavigationView.Tab(group: group, band: region.divided(atDistance: height, from: .minYEdge).slice.offsetBy(dx: -display.minX, dy: -display.minY)) : nil
            } : []
        let segments = DisplayDirection.allCases.flatMap { side -> [WorkspaceNavigationView.Peek] in
            let peeks = navigation.peeks.filter { $0.edge == side }
            return peeks.indexed().map { index, peek in WorkspaceNavigationView.Peek(item: peek, index: index, count: peeks.count) }
        }
        let controls = Array(Set(navigation.peeks.map(\.edge))).map { configuration.hitBand(along: $0, of: display.size) } + tabs.map(\.band)
        let workspaceBand = navigation.workspaces.count > 1 ? Self.workspaceBand(for: navigation.workspaces, in: usable.offsetBy(dx: -display.minX, dy: -display.minY), excluding: controls) : nil
        let reach = controls + [workspaceBand].compactMap(\.self)
        panel.setHitRegion { point, _ in reach.contains { band in band.contains(point) } }
        panel.updateContent(WorkspaceNavigationView(navigation: navigation, peeks: segments, tabs: tabs, workspaceBand: workspaceBand, configuration: configuration, accent: accent, send: send))
        panel.show(at: .frame(display.applying(.quartzToAppKit)))
    }

    func hide() { panel.dismiss(animated: false) }

    private static func workspaceBand(for workspaces: [LogicalWorkspaceKey], in bounds: CGRect, excluding controls: [CGRect]) -> CGRect? {
        let measurement = NSPopUpButton(frame: .zero, pullsDown: false)
        measurement.addItems(withTitles: workspaces.map(\.navigationTitle))
        let measured = measurement.fittingSize
        let size = CGSize(width: min(measured.width, bounds.width), height: min(measured.height, bounds.height))
        let x = [bounds.midX - size.width / 2, bounds.minX, bounds.maxX - size.width] + controls.flatMap { [$0.minX - size.width, $0.maxX] }
        let y = [bounds.maxY - size.height, bounds.minY] + controls.flatMap { [$0.minY - size.height, $0.maxY] }
        let vacancy = product(y.uniqued(), Array(x.uniqued())).lazy.map { top, left in CGRect(origin: CGPoint(x: left, y: top), size: size) }.first { band in
            bounds.contains(band) && !controls.contains { band.intersection($0).isFiniteNonEmpty }
        }
        return bounds.isFiniteNonEmpty && size.isPositiveFinite ? vacancy ?? CGRect(origin: CGPoint(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height), size: size) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StripWorkspace {
    func edgePeeks(in bounds: CGRect, gap: Double, parked: Set<WindowID> = []) -> [StripEdgePeek] {
        let viewport = bounds.size[keyPath: axis.lanes.length]
        let tracks = columnTracks(viewportWidth: viewport, gap: gap, from: -self.viewport.viewOffset)
        return zip(columns.indexed(), tracks).compactMap { column, span -> StripEdgePeek? in
            let edge: DisplayDirection? =
                switch span.start {
                case ...(-span.length): axis.lanes.edges.near
                case viewport...: axis.lanes.edges.far
                case _ where column.element.members.allSatisfy(parked.contains): span.start + span.length / 2 < viewport / 2 ? axis.lanes.edges.near : axis.lanes.edges.far
                default: nil
                }
            return edge.map { side in StripEdgePeek(column: column.element.id, index: column.index, edge: side) }
        }
    }
}

extension LogicalWorkspaceKey { fileprivate var navigationTitle: String { String(localized: "Workspace \(slot.rawValue)") } }

// --- [COMPOSITION] ---------------------------------------------------------------------

struct WorkspaceNavigationView: View {
    struct Peek: Identifiable, Sendable {
        let item: StripEdgePeek
        let index: Int
        let count: Int
        var id: UUID { item.column }

        func segment(of band: CGRect) -> CGRect {
            switch item.edge.axis {
            case .horizontal:
                let height = band.height / CGFloat(count)
                return CGRect(x: band.minX, y: band.minY + CGFloat(index) * height, width: band.width, height: height)
            case .vertical:
                let width = band.width / CGFloat(count)
                return CGRect(x: band.minX + CGFloat(index) * width, y: band.minY, width: width, height: band.height)
            }
        }

        func marker(in band: CGRect, separator: CGFloat) -> CGRect {
            let segment = segment(of: band)
            let cross = item.edge.axis.opposite
            let halfGap = count > 1 ? min(separator / 2, segment.size[keyPath: cross.lanes.length] / 4) : 0
            return segment.insetBy(dx: cross == .horizontal ? halfGap : 0, dy: cross == .vertical ? halfGap : 0)
        }
    }

    struct Tab: Identifiable {
        let group: WorkspaceNavigation.Tabs
        let band: CGRect
        var id: WorkspaceNavigation.Tabs.ID { group.id }
    }

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale
    @State private var hovered: UUID?
    @FocusState private var focusedColumn: UUID?

    let navigation: WorkspaceNavigation
    let peeks: [Peek]
    let tabs: [Tab]
    let workspaceBand: CGRect?
    let configuration: WorkspaceNavigationConfiguration
    let accent: AdaptiveColor?
    let send: @MainActor (DesktopEvent) -> Void

    var body: some View {
        let highlighted = hovered.flatMap { id in peeks.contains { $0.id == id } ? id : nil } ?? focusedColumn
        let size = navigation.display.bounds.size
        let pixel = 1 / displayScale
        let configuration = configuration
        let hitTargets = peeks.map { peek in (id: peek.id, frame: peek.segment(of: configuration.hitBand(along: peek.item.edge, of: size))) }
        ZStack(alignment: .topLeading) {
            if !peeks.isEmpty {
                HUDMetalCanvas(
                    accent: accent,
                    passes: { _, context, _ in
                        let instances = peeks.map { peek -> WindowProxyInstanceInput in
                            let lit = highlighted == peek.id
                            let band = peek.marker(in: configuration.band(along: peek.item.edge, of: size, highlighted: lit), separator: context.pixelLength)
                            let edge: EdgeDirection =
                                switch peek.item.edge {
                                case .left: .left
                                case .right: .right
                                case .up: .top
                                case .down: .bottom
                                }
                            let extent = min(band.width, band.height)
                            return WindowProxyInstanceInput(
                                bounds: band, targetBounds: band, progress: 0, cornerRadii: .uniform(extent / 2), edgePeekExtent: Float(extent), edge: edge,
                                flags: lit ? [.hovered, .continuousCorners] : .continuousCorners)
                        }
                        return [
                            .windowProxies(
                                WindowProxyPassInput(
                                    rimColor: configuration.rimColor?.linearDisplayP3SIMD4 ?? context.theme.border, shadowColor: .zero,
                                    burnColor: configuration.indicatorColor?.linearDisplayP3SIMD4 ?? context.theme.accent, mode: .edgePeek, instances: instances, shadowFeather: 0,
                                    rimWidth: context.theme.hairlineWidth, hdrBoost: configuration.hdrBoost))
                        ]
                    }
                ).allowsHitTesting(false).accessibilityHidden(true)
            }
            ForEach(zip(peeks, hitTargets).map { (peek: $0.0, hit: $0.1.frame) }, id: \.peek.id) { peek, hit in
                let lit = highlighted == peek.id
                let band = peek.marker(in: configuration.band(along: peek.item.edge, of: size, highlighted: lit), separator: pixel)
                let tint = configuration.indicatorColor.map(AdaptiveColor.init(uniform:)) ?? accent ?? theme.colors.accent
                Button {
                    send(.stripCentered(workspace: navigation.workspace, columnID: peek.id))
                } label: {
                    Rectangle().fill(.clear).frame(width: hit.width, height: hit.height).overlay {
                        Capsule().fill(lit ? tint : theme.colors[.highlight]).frame(width: band.width, height: band.height).position(x: band.midX - hit.minX, y: band.midY - hit.minY)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).focused($focusedColumn, equals: peek.id).onMoveCommand { direction in
                    switch RovingFocus.nearest(from: peek.id, direction: direction, in: hitTargets) {
                    case let target?: focusedColumn = target
                    case nil: ()
                    }
                }.onHoverIntent { admitted in hovered = admitted ? peek.id : hovered == peek.id ? nil : hovered }.position(x: hit.midX, y: hit.midY).accessibilityLabel(
                    "Center off-screen column \(peek.item.index + 1)")
            }
            ForEach(tabs) { tab in
                let group = tab.group
                let items = group.members.map { window in OptionItem(id: window.id, title: "\(window.title.isEmpty ? window.appName : window.title)") }
                let selection = Binding(get: { group.active.id }) { id in
                    switch group.members.first(where: { $0.id == id }) {
                    case let member?: send(.tabSelected(workspace: navigation.workspace, member: member))
                    case nil: ()
                    }
                }
                ViewThatFits(in: .horizontal) {
                    OptionControl("Windows", items: items, selection: .single(selection), presentation: .segmented).fixedSize(horizontal: true, vertical: false)
                    OptionControl("Windows", items: items, selection: .single(selection))
                }.environment(\.layoutDirection, layoutDirection).frame(width: tab.band.width, height: tab.band.height).position(x: tab.band.midX, y: tab.band.midY)
            }
            if let workspaceBand {
                Picker(
                    "Workspace",
                    selection: Binding(get: { navigation.workspace }, set: { destination in send(.execute(command: .workspace(action: .switchTo(slot: destination.slot, on: destination.surface)))) })
                ) { ForEach(navigation.workspaces, id: \.self) { workspace in Text(workspace.navigationTitle).tag(workspace) } }.labelsHidden().pickerStyle(.menu).environment(
                    \.layoutDirection, layoutDirection
                ).frame(width: workspaceBand.width, height: workspaceBand.height).position(x: workspaceBand.midX, y: workspaceBand.midY)
            }
        }.frame(width: size.width, height: size.height).environment(\.layoutDirection, .leftToRight)
    }
}
