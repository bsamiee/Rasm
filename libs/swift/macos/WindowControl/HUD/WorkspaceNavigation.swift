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
        Self(
            tabHeight: tabHeight.map { max(0, $0) }, peekSize: max(0, peekSize), marginRatio: min(max(marginRatio, 0), 0.5), hitOutset: max(0, hitOutset), indicatorColor: indicatorColor,
            rimColor: rimColor, hdrBoost: max(0, hdrBoost))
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
    private static let tabHeight = NSSegmentedControl(labels: [""], trackingMode: .selectOne, target: nil, action: nil).fittingSize.height

    private let send: @MainActor (DesktopEvent) -> Void
    private let panel: SurfacePanel<WorkspaceNavigationView>
    private var measured: (titles: [String], bounds: CGRect, controls: [CGRect], band: CGRect?)?

    init(host: PanelHost = .live, send: @escaping @MainActor (DesktopEvent) -> Void) {
        self.send = send
        var profile = PanelProfile.hudOverlay(interactive: true)
        profile.keyFocus = .whenNeeded
        profile.collectionPolicy = profile.collectionPolicy.subtracting(.ignoresCycle).union(.participatesInCycle)
        panel = SurfacePanel(profile: profile, host: host)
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
        let segments = Direction.allCases.flatMap { side -> [WorkspaceNavigationView.Peek] in
            let peeks = navigation.peeks.filter { $0.edge == side }
            return peeks.indexed().map { index, peek in WorkspaceNavigationView.Peek(item: peek, index: index, count: peeks.count) }
        }
        let controls = Array(Set(navigation.peeks.map(\.edge))).map { configuration.hitBand(along: $0, of: display.size) } + tabs.map(\.band)
        let workspaceBand = navigation.workspaces.count > 1 ? workspaceBand(for: navigation.workspaces, in: usable.offsetBy(dx: -display.minX, dy: -display.minY), excluding: controls) : nil
        let reach = controls + [workspaceBand].compactMap(\.self)
        panel.setHitRegion { point, _ in reach.contains { band in band.contains(point) } }
        switch navigation.display.appKitFrame {
        case let frame? where frame.size == display.size:
            panel.show(at: .frame(frame), referenceScreen: navigation.display.id.screen) {
                WorkspaceNavigationView(
                    navigation: navigation, peeks: IdentifiedArray(uniqueElements: segments), tabs: tabs, workspaceBand: workspaceBand, configuration: configuration, accent: accent, send: send)
            }
        case .some, nil: hide()
        }
    }

    private func workspaceBand(for workspaces: [LogicalWorkspaceKey], in bounds: CGRect, excluding controls: [CGRect]) -> CGRect? {
        let titles = workspaces.map(\.navigationTitle)
        let isMeasured = measured.map { held in (held.titles, held.bounds, held.controls) == (titles, bounds, controls) } == true
        let band = isMeasured ? measured?.band : Self.workspaceBand(titled: titles, in: bounds, excluding: controls)
        measured = (titles, bounds, controls, band)
        return band
    }

    private static func workspaceBand(titled titles: [String], in bounds: CGRect, excluding controls: [CGRect]) -> CGRect? {
        let segments = NSSegmentedControl(labels: titles, trackingMode: .selectOne, target: nil, action: nil).fittingSize
        let menu = NSPopUpButton(frame: .zero, pullsDown: false)
        menu.addItems(withTitles: titles)
        let vacant = [segments, menu.fittingSize].firstNonNil { size in vacancy(for: size, in: bounds, excluding: controls) }
        let compact = CGSize(width: min(menu.fittingSize.width, bounds.width), height: min(menu.fittingSize.height, bounds.height))
        return vacant
            ?? (controls.isEmpty && bounds.isFiniteNonEmpty && compact.isPositiveFinite
                ? CGRect(origin: CGPoint(x: bounds.midX - compact.width / 2, y: bounds.maxY - compact.height), size: compact) : nil)
    }

    private static func vacancy(for size: CGSize, in bounds: CGRect, excluding controls: [CGRect]) -> CGRect? {
        let x = [bounds.midX - size.width / 2, bounds.minX, bounds.maxX - size.width] + controls.flatMap { control in [control.minX - size.width, control.maxX] }
        let y = [bounds.maxY - size.height, bounds.minY] + controls.flatMap { control in [control.minY - size.height, control.maxY] }
        let vacant = product(y.uniqued(), Array(x.uniqued())).lazy.map { top, left in CGRect(origin: CGPoint(x: left, y: top), size: size) }.first { band in
            bounds.contains(band) && !controls.contains { control in band.intersection(control).isFiniteNonEmpty }
        }
        return bounds.isFiniteNonEmpty && size.isPositiveFinite ? vacant : nil
    }

    func hide() { panel.dismiss(animated: false) }
}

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
        let hitTargets = peeks.map { peek in (id: peek.id, frame: peek.segment(of: configuration.hitBand(along: peek.item.edge, of: size))) }
        ZStack(alignment: .topLeading) {
            ForEach(zip(peeks, hitTargets).map { (peek: $0.0, hit: $0.1.frame) }, id: \.peek.id) { peek, hit in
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
                    ForEach(group.members, id: \.id) { window in Text(verbatim: window.title.isEmpty ? window.appName : window.title).tag(window.id) }
                }.labelsHidden()
                ViewThatFits(in: .horizontal) {
                    windows.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                    windows.pickerStyle(.menu)
                }.environment(\.layoutDirection, layoutDirection).frame(width: tab.band.width, height: tab.band.height).position(x: tab.band.midX, y: tab.band.midY).contextMenu {
                    hiddenWorkspaces
                }
            }
            workspaceBand.map { workspaceBand in
                ViewThatFits(in: .horizontal) {
                    workspacePicker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                    workspacePicker.pickerStyle(.menu)
                }.labelsHidden().environment(\.layoutDirection, layoutDirection).frame(width: workspaceBand.width, height: workspaceBand.height).position(x: workspaceBand.midX, y: workspaceBand.midY)
            }
        }.frame(width: size.width, height: size.height).environment(\.layoutDirection, .leftToRight)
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
