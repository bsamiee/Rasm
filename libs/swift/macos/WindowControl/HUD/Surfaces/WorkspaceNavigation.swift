internal import Algorithms
internal import AppKit
internal import Interface
public import CoreGraphics
public import Color
internal import Effects
internal import Foundation
internal import ShaderLayout
internal import SwiftUI
internal import Tagged
internal import Desktop
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct StripEdgePeek: Hashable, Sendable {
    let column: UUID
    let index: Int
    let edge: DisplayDirection
}

public struct WorkspaceNavigationConfiguration: Codable, Equatable, Sendable {
    public var tabHeight: CGFloat?
    public var peekSize: CGFloat
    public var marginRatio: CGFloat
    public var hitOutset: CGFloat
    public var indicatorColor: PerceptualColor?
    public var rimColor: PerceptualColor?
    public var hdrBoost: Float

    public init(
        tabHeight: CGFloat? = nil, peekSize: CGFloat = 1, marginRatio: CGFloat = 0.08, hitOutset: CGFloat = 6, indicatorColor: PerceptualColor? = nil, rimColor: PerceptualColor? = nil,
        hdrBoost: Float = 0.15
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
        let active: WindowSnapshot
        let members: [WindowSnapshot]
        var id: WindowSnapshot.ID { members.first?.id ?? active.id }
    }

    let workspace: LogicalWorkspaceKey
    let display: DisplayFrame
    let peeks: [StripEdgePeek]
    let tabs: [Tabs]

    init?(_ key: LogicalWorkspaceKey, in desktop: DesktopState) {
        switch desktop.projection(for: key) {
        case let shown? where desktop.isWorkspaceVisible(key):
            workspace = key
            display = shown.display
            let settings = desktop.settings.overlays.navigation
            peeks =
                shown.strip.map { strip in
                    let edges = strip.axis.lanes.edges
                    let hidden = settings.peekSize > 0 && settings.marginRatio < 0.5 ? strip.edgePeeks(in: shown.bounds, gap: desktop.policy.padding.windowGap) : []
                    return [hidden.last { $0.edge == edges.near }, hidden.first { $0.edge == edges.far }].compactMap(\.self)
                } ?? []
            let order = shown.strip?.columns.flatMap(\.members) ?? shown.tree?.windowIDs ?? []
            let tiled = Dictionary(grouping: order) { shown.backgroundTabs[$0] ?? $0 }.compactMap { owner, ids -> Tabs? in
                let members = ids.compactMap { desktop.windows[$0] }
                return shown.frames[owner] != nil && members.count > 1 ? desktop.windows[owner].map { Tabs(active: $0, members: members) } : nil
            }
            let zoned = desktop.zoneTabs.compactMap { slot, group -> Tabs? in
                let members = group.windowIDs.compactMap { id in shown.floatingFrames[id].flatMap { _ in desktop.windows[id] } }
                let active = members.first { $0.id == group.activeWindowID } ?? members.first
                return slot.surface == key.surface && members.count > 1 ? active.map { Tabs(active: $0, members: members) } : nil
            }
            tabs = settings.tabHeight == 0 ? [] : (tiled + zoned).sorted { lhs, rhs in lhs.id < rhs.id }
            switch (peeks.isEmpty, tabs.isEmpty) {
            case (true, true): return nil
            default: break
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
        panel = SurfacePanel(profile: .hudOverlay(interactive: true), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { WorkspaceNavigationView?.none }
    }

    func show(_ navigation: WorkspaceNavigation, configuration: WorkspaceNavigationConfiguration, accent: AdaptiveColor?) {
        let display = navigation.display.bounds
        let height = configuration.tabHeight ?? Self.tabHeight
        let tabs: [WorkspaceNavigationView.Tab] =
            height > 0
            ? navigation.tabs.compactMap { group in
                let region = group.active.frame.intersection(navigation.display.usableBounds)
                return region.isFiniteNonEmpty
                    ? WorkspaceNavigationView.Tab(group: group, band: region.divided(atDistance: height, from: .minYEdge).slice.offsetBy(dx: -display.minX, dy: -display.minY)) : nil
            } : []
        let reach = navigation.peeks.map { configuration.hitBand(along: $0.edge, of: display.size) } + tabs.map(\.band)
        panel.setHitRegion { point, _ in reach.contains { band in band.contains(point) } }
        panel.updateContent(WorkspaceNavigationView(navigation: navigation, tabs: tabs, configuration: configuration, accent: accent, send: send))
        panel.show(at: .frame(display.applying(.quartzToAppKit)))
    }

    func hide() { panel.dismiss(animated: false) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StripWorkspace {
    func edgePeeks(in bounds: CGRect, gap: Double) -> [StripEdgePeek] {
        let viewport = bounds.size[keyPath: axis.lanes.length]
        let tracks = columnTracks(viewportWidth: viewport, gap: gap, from: -self.viewport.viewOffset)
        return zip(columns.indexed(), tracks).compactMap { column, span -> StripEdgePeek? in
            let edge: DisplayDirection? =
                switch span.start {
                case ...(-span.length): axis.lanes.edges.near
                case viewport...: axis.lanes.edges.far
                default: nil
                }
            return edge.map { side in StripEdgePeek(column: column.element.id, index: column.index, edge: side) }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct WorkspaceNavigationView: View {
    struct Tab: Identifiable {
        let group: WorkspaceNavigation.Tabs
        let band: CGRect
        var id: WindowSnapshot.ID { group.id }
    }

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var hovered: UUID?

    let navigation: WorkspaceNavigation
    let tabs: [Tab]
    let configuration: WorkspaceNavigationConfiguration
    let accent: AdaptiveColor?
    let send: @MainActor (DesktopEvent) -> Void

    var body: some View {
        let highlighted = hovered
        let peeks = navigation.peeks
        let size = navigation.display.bounds.size
        ZStack(alignment: .topLeading) {
            if !peeks.isEmpty {
                HUDMetalCanvas(
                    accent: accent,
                    passes: { _, context, _ in
                        let instances = peeks.map { peek -> WindowProxyInstanceInput in
                            let lit = highlighted == peek.column
                            let band = configuration.band(along: peek.edge, of: size, highlighted: lit)
                            let edge: EdgeDirection =
                                switch peek.edge {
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
            ForEach(peeks, id: \.column) { peek in
                let lit = hovered == peek.column
                let band = configuration.band(along: peek.edge, of: size, highlighted: lit)
                let hit = configuration.hitBand(along: peek.edge, of: size)
                let tint = configuration.indicatorColor.map(AdaptiveColor.init(uniform:)) ?? accent ?? theme.colors.accent
                Button {
                    send(.stripCentered(workspace: navigation.workspace, columnID: peek.column))
                } label: {
                    Rectangle().fill(.clear).frame(width: hit.width, height: hit.height).overlay {
                        Capsule().fill(lit ? tint : theme.colors[.highlight]).frame(width: band.width, height: band.height).position(x: band.midX - hit.minX, y: band.midY - hit.minY)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).onHoverIntent { admitted in hovered = admitted ? peek.column : hovered == peek.column ? nil : hovered }.position(x: hit.midX, y: hit.midY).accessibilityLabel(
                    "Center off-screen column \(peek.index + 1)")
            }
            ForEach(tabs) { tab in
                let group = tab.group
                let items = group.members.map { window in OptionItem(id: window.id, title: "\(window.title.isEmpty ? window.appName : window.title)") }
                let selection = Binding(get: { group.active.id }) { id in
                    if let member = group.members.first(where: { $0.id == id }) { send(.tabSelected(workspace: navigation.workspace, member: member)) }
                }
                ViewThatFits(in: .horizontal) {
                    OptionControl("Windows", items: items, selection: .single(selection), presentation: .segmented).fixedSize(horizontal: true, vertical: false)
                    OptionControl("Windows", items: items, selection: .single(selection))
                }.environment(\.layoutDirection, layoutDirection).frame(width: tab.band.width, height: tab.band.height).position(x: tab.band.midX, y: tab.band.midY)
            }
        }.frame(width: size.width, height: size.height).environment(\.layoutDirection, .leftToRight)
    }
}
