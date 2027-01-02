internal import Algorithms
internal import AppKit
internal import CasePathsCore
public import Color
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import MemberwiseInit
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct WorkspaceNavigationConfiguration: Equatable, Sendable {
    public var tabEdge: Direction = .up
    public var tabHeight: CGFloat? = nil
    public var workspaceAlignment: CGPoint = CGPoint(x: 0.5, y: 1)
    public var marginWidth: CGFloat = 1
    public var marginRatio: CGFloat = 0.08
    public var hitOutset: CGFloat = 6
    public var indicatorColor: PerceptualColor? = nil
    public var rimColor: PerceptualColor? = nil
    public var hdrBoost: Float = 0.15

    var clamped: Self {
        let standard = Self()
        var result = self
        result.tabHeight = tabHeight.finiteLength
        result.workspaceAlignment = workspaceAlignment.isFinite ? workspaceAlignment.clamped(to: CGRect(x: 0, y: 0, width: 1, height: 1)) : standard.workspaceAlignment
        result.marginWidth = marginWidth.clamped(fallback: standard.marginWidth)
        result.marginRatio = marginRatio.clamped(to: 0...0.5, fallback: standard.marginRatio)
        result.hitOutset = hitOutset.clamped(fallback: standard.hitOutset)
        result.hdrBoost = hdrBoost.clamped(fallback: standard.hdrBoost)
        return result
    }

    func band(along edge: Direction, of size: CGSize, highlighted: Bool = false) -> CGRect {
        let width = min(marginWidth + (highlighted ? hitOutset : 0), size[keyPath: edge.axis.length])
        let strip = CGRect(origin: .zero, size: size).divided(atDistance: width, from: edge.rectEdge).slice
        let inset = size[keyPath: edge.axis.opposite.length] * marginRatio
        return strip.insetBy(dx: inset * CGFloat(abs(edge.step.dy)), dy: inset * CGFloat(abs(edge.step.dx)))
    }

    func hitBand(along edge: Direction, of size: CGSize) -> CGRect { band(along: edge, of: size).insetBy(dx: -hitOutset, dy: -hitOutset).intersection(CGRect(origin: .zero, size: size)) }
}

struct StripEdgeMargin: Hashable, Sendable {
    let column: UUID
    let index: Int
    let edge: Direction
    let titles: [String]
}

struct WorkspaceNavigation: Equatable, Sendable {
    struct Tabs: Equatable, Identifiable, Sendable {
        enum ID: Hashable, Comparable, Sendable {
            case layout(WindowSnapshot.ID)
            case zone(Int)
        }

        let id: ID
        let active: WindowSnapshot
        let members: IdentifiedArrayOf<WindowSnapshot>
        let region: CGRect
    }

    let workspace: LogicalWorkspaceKey
    let workspaces: [LogicalWorkspaceKey]
    let display: Display
    let margins: [StripEdgeMargin]
    let tabs: [Tabs]

    init?(_ key: LogicalWorkspaceKey, in desktop: DesktopState) {
        let settings = desktop.settings.overlays.navigation
        let projection = desktop.isWorkspaceVisible(key) ? desktop.projection(for: key) : nil
        let workspaces = desktop.workspaceKeys.filter { workspace in workspace.surface == key.surface }.sorted { lhs, rhs in lhs.slot < rhs.slot }
        let strip = settings.marginWidth > 0 && settings.marginRatio < 0.5 ? projection?.content.strip : nil
        let margins = strip.map { columns, geometry in columns.edgeMargins(using: geometry, offscreen: projection?.offscreen ?? []) { id in desktop.windows[id]?.displayTitle } } ?? []
        let tabs = settings.tabHeight == 0 ? [] : projection?.tabs(on: key.surface, in: desktop) ?? []
        switch projection {
        case let shown? where workspaces.count > 1 || !margins.isEmpty || !tabs.isEmpty:
            (workspace, self.workspaces, display, self.margins, self.tabs) = (key, workspaces, shown.display, margins, tabs)
        case .some, nil: return nil
        }
    }
}

@MainActor final class WorkspaceNavigationController {
    private let appearance: OverlayAppearance
    private let send: @MainActor (DesktopEvent) -> Void
    private let panel: SurfacePanel<WorkspaceNavigationView>
    private var measured: (titles: [String], font: NSFont, segments: CGSize, menu: CGSize)?
    private var fitted: (bounds: CGRect, alignment: CGPoint, controls: [CGRect], band: CGRect?)?

    init(host: PanelHost = .live, appearance: OverlayAppearance = .standard, send: @escaping @MainActor (DesktopEvent) -> Void) {
        (self.appearance, self.send) = (appearance, send)
        var profile = PanelProfile.hudOverlay(interactive: true)
        profile.keyFocus = .whenNeeded
        profile.collectionPolicy = profile.collectionPolicy.subtracting(.ignoresCycle).union(.participatesInCycle)
        panel = SurfacePanel(profile: profile, theme: appearance.theme ?? .system, host: host)
    }

    func hide() { panel.dismiss(animated: false) }

    func show(_ navigation: WorkspaceNavigation, configuration: WorkspaceNavigationConfiguration, accent: AdaptiveColor?) {
        let display = navigation.display.bounds
        let usable = navigation.display.usableBounds
        let environment = appearance.environment(scale: navigation.display.effectiveScale)
        let font = panel.theme.typography.body.resolve(in: environment.fontResolutionContext).ctFont as NSFont
        let sizes = controlSizes(for: navigation.workspaces.map(\.title), font: font)
        let bar = CGSize(width: sizes.menu.width, height: configuration.tabHeight ?? sizes.segments.height)
        let tabs = navigation.tabs.compactMap { group -> WorkspaceNavigationView.Tab? in
            let region = group.region.intersection(usable)
            let side = region.divided(atDistance: bar[keyPath: configuration.tabEdge.axis.length], from: configuration.tabEdge.rectEdge).slice
            let band = side.divided(atDistance: bar.height, from: .minYEdge).slice
            return region.isFiniteNonEmpty && band.isFiniteNonEmpty ? WorkspaceNavigationView.Tab(group: group, band: band.offsetBy(dx: -display.minX, dy: -display.minY)) : nil
        }
        let groups = Dictionary(grouping: navigation.margins, by: \.edge)
        let edges = Direction.allCases.compactMap { side in groups[side].map { margins in (margins: margins, hit: configuration.hitBand(along: side, of: display.size)) } }
        let segments = edges.flatMap { edge in
            edge.margins.indexed().map { index, margin in WorkspaceNavigationView.EdgeMargin(item: margin, index: index, count: edge.margins.count, hitBand: edge.hit) }
        }
        let controls = edges.map(\.hit) + tabs.map(\.band)
        let workspaceBand =
            navigation.workspaces.count > 1 ? workspaceBand(for: sizes, in: usable.offsetBy(dx: -display.minX, dy: -display.minY), at: configuration.workspaceAlignment, excluding: controls) : nil
        let reach = controls + [workspaceBand].compactMap(\.self)
        panel.setHitRegion { point, _ in reach.contains { band in band.contains(point) } }
        let frame = navigation.display.appKitFrame.flatMap { $0.size == display.size ? PanelPlacement.frame($0) : nil }
        panel.place(on: navigation.display, at: frame) {
            WorkspaceNavigationView(
                navigation: navigation, margins: IdentifiedArray(uniqueElements: segments), tabs: tabs, workspaceBand: workspaceBand, configuration: configuration, accent: accent, send: send)
        }
    }

    private func controlSizes(for titles: [String], font: NSFont) -> (segments: CGSize, menu: CGSize) {
        switch measured {
        case let held? where held.titles == titles && held.font == font: return (held.segments, held.menu)
        case .some, nil:
            let segments = NSSegmentedControl(labels: titles, trackingMode: .selectOne, target: nil, action: nil)
            let menu = NSPopUpButton(frame: .zero, pullsDown: false)
            (segments.font, menu.font) = (font, font)
            menu.addItems(withTitles: titles)
            let sizes = (segments.fittingSize, menu.fittingSize)
            measured = (titles, font, sizes.0, sizes.1)
            fitted = nil
            return sizes
        }
    }

    private func workspaceBand(for sizes: (segments: CGSize, menu: CGSize), in bounds: CGRect, at alignment: CGPoint, excluding controls: [CGRect]) -> CGRect? {
        switch fitted {
        case let cached? where cached.bounds == bounds && cached.alignment == alignment && cached.controls == controls: return cached.band
        case .some, nil:
            let vacant = [sizes.segments, sizes.menu].firstNonNil { size in Self.vacancy(for: size, in: bounds, at: alignment, excluding: controls) }
            let compact = CGSize(width: min(sizes.menu.width, bounds.width), height: min(sizes.menu.height, bounds.height))
            let band = vacant ?? (controls.isEmpty && bounds.isFiniteNonEmpty && compact.isPositiveFinite ? CGRect(origin: Self.origin(of: compact, in: bounds, at: alignment), size: compact) : nil)
            fitted = (bounds, alignment, controls, band)
            return band
        }
    }

    private static func origin(of size: CGSize, in bounds: CGRect, at alignment: CGPoint) -> CGPoint {
        CGPoint(x: bounds.minX + (bounds.width - size.width) * alignment.x, y: bounds.minY + (bounds.height - size.height) * alignment.y)
    }

    private static func vacancy(for size: CGSize, in bounds: CGRect, at alignment: CGPoint, excluding controls: [CGRect]) -> CGRect? {
        let preferred = origin(of: size, in: bounds, at: alignment)
        let x = [preferred.x, bounds.minX, bounds.maxX - size.width] + controls.flatMap { control in [control.minX - size.width, control.maxX] }
        let y = [preferred.y, bounds.maxY - size.height, bounds.minY] + controls.flatMap { control in [control.minY - size.height, control.maxY] }
        let candidates = product(y.uniqued(), Array(x.uniqued()))
        return bounds.isFiniteNonEmpty && size.isPositiveFinite
            ? candidates.firstNonNil { top, left in
                let band = CGRect(origin: CGPoint(x: left, y: top), size: size)
                return bounds.contains(band) && !controls.contains { control in band.intersection(control).isFiniteNonEmpty } ? band : nil
            } : nil
    }
}

struct WorkspaceNavigationView: View {
    struct EdgeMargin: Identifiable, Sendable {
        let item: StripEdgeMargin
        let index: Int
        let count: Int
        let hitBand: CGRect

        var id: UUID { item.column }

        func segment(of band: CGRect) -> CGRect {
            let axis = item.edge.axis.opposite
            let length = band.size[keyPath: axis.length] / CGFloat(count)
            let edge = axis.edges.near.rectEdge
            return band.divided(atDistance: CGFloat(index) * length, from: edge).remainder.divided(atDistance: length, from: edge).slice
        }

        func marker(in band: CGRect, separator: CGFloat) -> CGRect {
            let segment = segment(of: band)
            let cross = item.edge.axis.opposite
            let halfGap = count > 1 ? min(separator / 2, segment.size[keyPath: cross.length] / 4) : 0
            let inset = cross.point(halfGap)
            return segment.insetBy(dx: inset.x, dy: inset.y)
        }
    }

    struct Tab: Identifiable {
        let group: WorkspaceNavigation.Tabs
        let band: CGRect

        var id: WorkspaceNavigation.Tabs.ID { group.id }
    }

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var hovered: UUID?
    @FocusState private var focusedColumn: UUID?

    let navigation: WorkspaceNavigation
    let margins: IdentifiedArrayOf<EdgeMargin>
    let tabs: [Tab]
    let workspaceBand: CGRect?
    let configuration: WorkspaceNavigationConfiguration
    let accent: AdaptiveColor?
    let send: @MainActor (DesktopEvent) -> Void

    var body: some View {
        let highlighted = hovered.flatMap { id in margins.ids.contains(id) ? id : nil } ?? focusedColumn
        let size = navigation.display.bounds.size
        let tint = configuration.indicatorColor.map(AdaptiveColor.init(uniform:)) ?? accent ?? theme.colors.accent
        let lifted = AdaptiveColor(SwiftUI.Color(tint.resolved(for: colorScheme, contrast: contrast)).exposureAdjust(log2(1 + Double(configuration.hdrBoost))))
        let rim = configuration.rimColor.map(AdaptiveColor.init(uniform:)) ?? theme.colors[.border]
        let hitTargets = margins.map { margin in (id: margin.id, frame: margin.segment(of: margin.hitBand)) }
        ZStack(alignment: .topLeading) {
            ForEach(margins.indexed(), id: \.element.id) { index, margin in
                let hit = hitTargets[index].frame
                let lit = highlighted == margin.id
                let band = margin.marker(in: configuration.band(along: margin.item.edge, of: size, highlighted: lit), separator: pixelLength)
                let (fill, range, border) = lit ? (lifted, SwiftUI.Image.DynamicRange.high, CGFloat(1)) : (theme.colors[.highlight], .standard, 0)
                Button {
                    send(.stripCentered(workspace: navigation.workspace, columnID: margin.id))
                } label: {
                    Rectangle().fill(.clear).frame(width: hit.width, height: hit.height).overlay {
                        Capsule().fill(fill).allowedDynamicRange(range).hairlineBorder(rim, in: Capsule(), widthMultiplier: border).frame(width: band.width, height: band.height).position(
                            x: band.midX - hit.minX, y: band.midY - hit.minY)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).focused($focusedColumn, equals: margin.id).onMoveCommand { direction in
                    focusedColumn = RovingFocus.nearest(from: margin.id, direction: direction, in: hitTargets) ?? focusedColumn
                }.onHoverIntent(margin.id, tracking: $hovered).position(x: hit.midX, y: hit.midY).help(margin.item.titles.formatted()).accessibilityLabel(
                    Text("Center \(margin.item.titles.formatted())", bundle: .module)
                ).contextMenu { hiddenWorkspaces }
            }
            ForEach(tabs) { tab in
                let selection = Binding(get: { tab.group.active }) { member in send(.tabSelected(workspace: navigation.workspace, member: member)) }
                let windows = Picker(LocalizedStringResource("Windows", bundle: .module), selection: selection) {
                    ForEach(tab.group.members) { window in Text(verbatim: window.displayTitle).tag(window) }
                }
                fitted(windows, in: tab.band).contextMenu { hiddenWorkspaces }
            }
            workspaceBand.map { fitted(workspacePicker, in: $0) }
        }.frame(width: size.width, height: size.height).font(theme.typography.body).environment(\.layoutDirection, .leftToRight)
    }

    private func fitted(_ picker: some View, in band: CGRect) -> some View {
        ViewThatFits(in: .horizontal) {
            picker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
            picker.pickerStyle(.menu)
        }.labelsHidden().environment(\.layoutDirection, layoutDirection).frame(width: band.width, height: band.height).position(x: band.midX, y: band.midY)
    }

    private var workspacePicker: some View {
        Picker(
            LocalizedStringResource("Workspace", bundle: .module),
            selection: Binding(get: { navigation.workspace }, set: { destination in send(.execute(command: .workspace(.switchTo(slot: destination.slot, on: destination.surface)))) })
        ) { ForEach(navigation.workspaces, id: \.self) { workspace in Text(workspace.title).tag(workspace) } }
    }

    @ContentBuilder private var hiddenWorkspaces: some View { workspaceBand == nil && navigation.workspaces.count > 1 ? workspacePicker : nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceProjection {
    fileprivate func tabs(on surface: ZoneSurfaceKey, in desktop: DesktopState) -> [WorkspaceNavigation.Tabs] {
        let tiled = Dictionary(grouping: content.members) { backgroundTabs[$0] ?? $0 }.compactMap { owner, ids -> WorkspaceNavigation.Tabs? in
            let members = IdentifiedArray(ids.compactMap { id in desktop.windows[id] }) { first, _ in first }
            return switch (members.first, members[id: owner], frames[owner]) {
            case (let first?, let active?, let region?) where members.count > 1: .init(id: .layout(first.id), active: active, members: members, region: region)
            case (_, _, _): nil
            }
        }
        let zoned = desktop.zoneTabs.lazy.filter { slot, _ in slot.surface == surface }.compactMap { slot, group -> WorkspaceNavigation.Tabs? in
            let members = IdentifiedArray(group.members.compactMap { id in floatingFrames[id] == nil ? nil : desktop.windows[id] }) { first, _ in first }
            let active = group.active.flatMap { id in members[id: id] } ?? members.first
            return switch (active, active.flatMap { floatingFrames[$0.id] }) {
            case (let active?, let region?) where members.count > 1: .init(id: .zone(slot.zoneIndex), active: active, members: members, region: region)
            case (_, _): nil
            }
        }
        return chain(tiled, zoned).sorted(using: KeyPathComparator(\.id))
    }
}

extension StripWorkspace {
    func edgeMargins(using geometry: Geometry? = nil, offscreen: Set<WindowID> = [], title: (WindowID) -> String? = { _ in nil }) -> [StripEdgeMargin] {
        zip(columns.indexed(), geometry?.tracks ?? tracks).compactMap { column, track -> StripEdgeMargin? in
            let start = track.start - viewport.offset
            let edge: Direction? =
                switch start {
                case ...(-track.length): axis.edges.near
                case viewportLength...: axis.edges.far
                case _ where column.element.members.allSatisfy(offscreen.contains): start + track.length / 2 < viewportLength / 2 ? axis.edges.near : axis.edges.far
                case _: nil
                }
            return edge.map { side in StripEdgeMargin(column: column.element.id, index: column.index, edge: side, titles: column.element.members.compactMap(title)) }
        }
    }
}
