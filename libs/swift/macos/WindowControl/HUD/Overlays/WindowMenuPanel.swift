internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class WindowMenuPanel {
    private var configuration: RadialMenuConfiguration<Int, OverlayLighting>
    private let appearance: OverlayAppearance
    private let send: @MainActor (RadialInput) -> Void
    private let panel: SurfacePanel<RadialMenuLayer<Int>>
    private var invocation: (menu: WindowMenu, accent: AdaptiveColor?)?

    init(configuration: RadialMenuConfiguration<Int, OverlayLighting> = .init(), appearance: OverlayAppearance = .standard, host: PanelHost = .live, send: @escaping @MainActor (RadialInput) -> Void) {
        (self.configuration, self.appearance, self.send) = (configuration, appearance, send)
        var theme = appearance.theme ?? .system
        theme.radialMenu.layoutDirection = .leftToRight
        panel = SurfacePanel(profile: .hudOverlay(), theme: theme, transitionConfiguration: theme.radialMenu.transition, host: host)
    }

    func show(_ menu: WindowMenu, accent: AdaptiveColor? = nil) {
        invocation = (menu, accent)
        refresh()
    }

    func hide() {
        invocation = nil
        refresh()
    }

    func configure(_ configuration: RadialMenuConfiguration<Int, OverlayLighting>) {
        self.configuration = configuration
        refresh()
    }

    func extents(of policy: DesktopPolicy, on displays: [Desktop.Display]) -> [Desktop.Display.ID: CGSize] {
        let menu = policy.windowMenu()
        return Dictionary(
            displays.filter(\.configuration.canPresent).map { display in
                let size = canvasSize(on: display, menu: menu, style: resolved(on: display))
                return (display.id, size)
            }, uniquingKeysWith: { first, _ in first })
    }

    private func canvasSize(on display: Desktop.Display, menu: RadialMenuSession<Int>.Tracking, style: RadialMenuStyle.Sectors) -> CGSize {
        let pixel = 1 / CGFloat(display.effectiveScale)
        return style.canvasSize(for: menu, pixelLength: pixel, overscan: appearance.overscan(pixelLength: pixel)) { part in appearance.menu(part, style, configuration.lighting) }
    }

    private func resolved(on display: Desktop.Display) -> RadialMenuStyle.Sectors {
        configuration.sectors(in: panel.theme, hairline: appearance.environment(scale: display.effectiveScale).hairlineWidth)
    }

    private func refresh() {
        switch (configuration.isHidden, invocation) {
        case (true, _), (_, nil): panel.dismiss(animated: false)
        case (false, let (window, accent)?):
            let (menu, display) = (window.menu, window.display)
            let style = resolved(on: display)
            let size = window.canvasSize ?? canvasSize(on: display, menu: menu, style: style)
            let frame = CGRect(origin: menu.origin, size: .zero).insetBy(dx: -size.width / 2, dy: -size.height / 2)
            let choice = window.choice
            let advances = choice?.advances ?? false
            let radius = menu.metrics.commitRadius
            panel.applyProfile(.hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(style.cornerRadius), interactive: advances))
            panel.setHitRegion { point, bounds in !advances || hypot(point.x - bounds.midX, point.y - bounds.midY) <= radius }
            let dispatch: @MainActor (RadialInput.Action) -> Void = { [send] action in send(RadialInput(invocation: window.invocation, action: action)) }
            let label: @MainActor (Int?) -> RadialMenuLabel? = { id in
                let command = id == menu.selected?.id ? choice?.command : id.flatMap { window.commands[$0] }
                return switch command {
                case let command? where window.permits(command): RadialMenuLabel(Text(command.descriptor.title), icon: RadialMenuLabel.Icon(command, on: display.uuid))
                case nil where id == nil: RadialMenuLabel(Text("No Window Action", bundle: .module), icon: .symbol(.system("interface.window")))
                case .some, nil: nil
                }
            }
            let advance: @MainActor () -> Void = { dispatch(.advance) }
            let center = advances ? (title: Text("Advance Window Action", bundle: .module), action: advance) : nil
            let placement = display.placement(of: frame).map { PanelPlacement.frame($0.appKit) }
            panel.place(on: display, at: placement) {
                RadialMenuLayer<Int>(
                    tracking: menu, configuration: configuration, size: size, pixelLength: 1 / display.effectiveScale, isSelected: choice != nil, invocation: window.invocation, accent: accent,
                    layers: appearance.menu, label: label, activate: { dispatch(.activate($0)) }, center: center)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialMenuLabel.Icon { fileprivate init(_ command: WindowCommand, on display: UUID) { self = command.region(on: display).map(Self.region) ?? .symbol(.system(command.descriptor.symbol)) } }
