internal import Algorithms
internal import AppKit
public import Color
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import MemberwiseInit
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WorkspaceNavigationConfiguration: Codable, Equatable, Sendable {
    public var tabHeight: CGFloat? = nil
    public var peekSize: CGFloat = 1
    public var marginRatio: CGFloat = 0.08
    public var hitOutset: CGFloat = 6
    public var indicatorColor: PerceptualColor? = nil
    public var rimColor: PerceptualColor? = nil
    public var hdrBoost: Float = 0.15

    var clamped: Self {
        let standard = Self()
        var result = self
        result.tabHeight = tabHeight.flatMap { height in height.isFinite ? max(0, height) : nil }
        result.peekSize = peekSize.clamped(fallback: standard.peekSize)
        result.marginRatio = marginRatio.clamped(to: 0...0.5, fallback: standard.marginRatio)
        result.hitOutset = hitOutset.clamped(fallback: standard.hitOutset)
        result.hdrBoost = hdrBoost.clamped(fallback: standard.hdrBoost)
        return result
    }

    func band(along edge: Direction, of size: CGSize, highlighted: Bool = false) -> CGRect {
        let width = min(peekSize + (highlighted ? hitOutset : 0), size[keyPath: edge.axis.length])
        let strip = CGRect(origin: .zero, size: size).divided(atDistance: width, from: edge.rectEdge).slice
        let inset = size[keyPath: edge.axis.opposite.length] * marginRatio
        return strip.insetBy(dx: inset * CGFloat(abs(edge.step.dy)), dy: inset * CGFloat(abs(edge.step.dx)))
    }

    func hitBand(along edge: Direction, of size: CGSize) -> CGRect { band(along: edge, of: size).insetBy(dx: -hitOutset, dy: -hitOutset).intersection(CGRect(origin: .zero, size: size)) }
}

@MainActor final class WorkspaceNavigationController {
    private let appearance: OverlayAppearance
    private let send: @MainActor (DesktopEvent) -> Void
    private let panel: SurfacePanel<WorkspaceNavigationView>
    private var measured: (titles: [String], font: NSFont, segments: CGSize, menu: CGSize)?
    private var fitted: (bounds: CGRect, controls: [CGRect], band: CGRect?)?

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
        let environment = appearance.environment(scale: navigation.display.drawingScale)
        let font = panel.theme.typography.body.resolve(in: environment.fontResolutionContext).ctFont as NSFont
        let sizes = controlSizes(for: navigation.workspaces.map(\.navigationTitle), font: font)
        let height = configuration.tabHeight ?? sizes.segments.height
        let tabs: [WorkspaceNavigationView.Tab] =
            height > 0
            ? navigation.tabs.compactMap { group in
                let region = group.region.intersection(usable)
                return region.isFiniteNonEmpty
                    ? WorkspaceNavigationView.Tab(group: group, band: region.divided(atDistance: height, from: .minYEdge).slice.offsetBy(dx: -display.minX, dy: -display.minY)) : nil
            } : []
        let groups = Dictionary(grouping: navigation.peeks, by: \.edge)
        let edges = Direction.allCases.compactMap { side in groups[side].map { peeks in (peeks: peeks, hit: configuration.hitBand(along: side, of: display.size)) } }
        let segments = edges.flatMap { edge in edge.peeks.indexed().map { index, peek in WorkspaceNavigationView.Peek(item: peek, index: index, count: edge.peeks.count, hitBand: edge.hit) } }
        let controls = edges.map(\.hit) + tabs.map(\.band)
        let workspaceBand = navigation.workspaces.count > 1 ? workspaceBand(for: sizes, in: usable.offsetBy(dx: -display.minX, dy: -display.minY), excluding: controls) : nil
        let reach = controls + [workspaceBand].compactMap(\.self)
        panel.setHitRegion { point, _ in reach.contains { band in band.contains(point) } }
        let presented = navigation.display.appKitFrame.map { frame in
            frame.size == display.size && !navigation.display.isRetired
                && panel.show(at: .frame(frame), referenceScreen: navigation.display.id.screen) {
                    WorkspaceNavigationView(
                        navigation: navigation, peeks: IdentifiedArray(uniqueElements: segments), tabs: tabs, workspaceBand: workspaceBand, configuration: configuration, accent: accent, send: send)
                }
        }
        switch presented {
        case true: ()
        default: hide()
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

    private func workspaceBand(for sizes: (segments: CGSize, menu: CGSize), in bounds: CGRect, excluding controls: [CGRect]) -> CGRect? {
        switch fitted {
        case let cached? where cached.bounds == bounds && cached.controls == controls: return cached.band
        case .some, nil:
            let vacant = [sizes.segments, sizes.menu].firstNonNil { size in Self.vacancy(for: size, in: bounds, excluding: controls) }
            let compact = CGSize(width: min(sizes.menu.width, bounds.width), height: min(sizes.menu.height, bounds.height))
            let band =
                vacant
                ?? (controls.isEmpty && bounds.isFiniteNonEmpty && compact.isPositiveFinite
                    ? CGRect(origin: CGPoint(x: bounds.midX - compact.width / 2, y: bounds.maxY - compact.height), size: compact) : nil)
            fitted = (bounds, controls, band)
            return band
        }
    }

    private static func vacancy(for size: CGSize, in bounds: CGRect, excluding controls: [CGRect]) -> CGRect? {
        let x = [bounds.midX - size.width / 2, bounds.minX, bounds.maxX - size.width] + controls.flatMap { control in [control.minX - size.width, control.maxX] }
        let y = [bounds.maxY - size.height, bounds.minY] + controls.flatMap { control in [control.minY - size.height, control.maxY] }
        let candidates = product(y.uniqued(), Array(x.uniqued()))
        return bounds.isFiniteNonEmpty && size.isPositiveFinite
            ? candidates.firstNonNil { top, left in
                let band = CGRect(origin: CGPoint(x: left, y: top), size: size)
                return bounds.contains(band) && !controls.contains { control in band.intersection(control).isFiniteNonEmpty } ? band : nil
            } : nil
    }
}

struct WorkspaceNavigationView: View {
    struct Peek: Identifiable, Sendable {
        let item: StripEdgePeek
        let index: Int
        let count: Int
        let hitBand: CGRect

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
            let halfGap = count > 1 ? min(separator / 2, segment.size[keyPath: cross.length] / 4) : 0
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var hovered: UUID?
    @FocusState private var focusedColumn: UUID?

    let navigation: WorkspaceNavigation
    let peeks: IdentifiedArrayOf<Peek>
    let tabs: [Tab]
    let workspaceBand: CGRect?
    let configuration: WorkspaceNavigationConfiguration
    let accent: AdaptiveColor?
    let send: @MainActor (DesktopEvent) -> Void

    var body: some View {
        let highlighted = hovered.flatMap { id in peeks.ids.contains(id) ? id : nil } ?? focusedColumn
        let size = navigation.display.bounds.size
        let pixel = 1 / displayScale
        let tint = configuration.indicatorColor.map(AdaptiveColor.init(uniform:)) ?? accent ?? theme.colors.accent
        let lifted = AdaptiveColor(SwiftUI.Color(tint.resolved(for: colorScheme, contrast: contrast)).exposureAdjust(log2(1 + Double(configuration.hdrBoost))))
        let rim = configuration.rimColor.map(AdaptiveColor.init(uniform:)) ?? theme.colors[.border]
        let hitTargets = peeks.map { peek in (id: peek.id, frame: peek.segment(of: peek.hitBand)) }
        ZStack(alignment: .topLeading) {
            ForEach(peeks.indexed(), id: \.element.id) { index, peek in
                let hit = hitTargets[index].frame
                let lit = highlighted == peek.id
                let band = peek.marker(in: configuration.band(along: peek.item.edge, of: size, highlighted: lit), separator: pixel)
                let (fill, range, border) = lit ? (lifted, SwiftUI.Image.DynamicRange.high, CGFloat(1)) : (theme.colors[.highlight], .standard, 0)
                Button {
                    send(.stripCentered(workspace: navigation.workspace, columnID: peek.id))
                } label: {
                    Rectangle().fill(.clear).frame(width: hit.width, height: hit.height).overlay {
                        Capsule().fill(fill).allowedDynamicRange(range).hairlineBorder(rim, in: Capsule(), widthMultiplier: border).frame(width: band.width, height: band.height).position(
                            x: band.midX - hit.minX, y: band.midY - hit.minY)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).focused($focusedColumn, equals: peek.id).onMoveCommand { direction in
                    focusedColumn = RovingFocus.nearest(from: peek.id, direction: direction, in: hitTargets) ?? focusedColumn
                }.onHoverIntent(peek.id, tracking: $hovered).position(x: hit.midX, y: hit.midY).help(peek.item.titles.formatted()).accessibilityLabel(
                    Text("Center \(peek.item.titles.formatted())", bundle: .module)
                ).contextMenu { hiddenWorkspaces }
            }
            ForEach(tabs) { tab in
                let group = tab.group
                let selection = Binding(get: { group.active.id }) { id in
                    switch group.members[id: id] {
                    case let member?: send(.tabSelected(workspace: navigation.workspace, member: member))
                    case nil: ()
                    }
                }
                let windows = Picker(LocalizedStringResource("Windows", bundle: .module), selection: selection) {
                    ForEach(group.members) { window in Text(verbatim: window.displayTitle).tag(window.id) }
                }.labelsHidden()
                ViewThatFits(in: .horizontal) {
                    windows.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                    windows.pickerStyle(.menu)
                }.environment(\.layoutDirection, layoutDirection).frame(width: tab.band.width, height: tab.band.height).position(x: tab.band.midX, y: tab.band.midY).contextMenu { hiddenWorkspaces }
            }
            workspaceBand.map { workspaceBand in
                ViewThatFits(in: .horizontal) {
                    workspacePicker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                    workspacePicker.pickerStyle(.menu)
                }.labelsHidden().environment(\.layoutDirection, layoutDirection).frame(width: workspaceBand.width, height: workspaceBand.height).position(x: workspaceBand.midX, y: workspaceBand.midY)
            }
        }.frame(width: size.width, height: size.height).font(theme.typography.body).environment(\.layoutDirection, .leftToRight)
    }

    private var workspacePicker: some View {
        Picker(
            LocalizedStringResource("Workspace", bundle: .module),
            selection: Binding(get: { navigation.workspace }, set: { destination in send(.execute(command: .workspace(.switchTo(slot: destination.slot, on: destination.surface)))) })
        ) { ForEach(navigation.workspaces, id: \.self) { workspace in Text(workspace.navigationTitle).tag(workspace) } }
    }

    @ContentBuilder private var hiddenWorkspaces: some View { workspaceBand == nil && navigation.workspaces.count > 1 ? workspacePicker : nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogicalWorkspaceKey { fileprivate var navigationTitle: String { String(localized: "Workspace \(slot.rawValue)", bundle: .module) } }
