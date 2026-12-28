internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class ElementHighlight {
    private struct Outline: View {
        let bounds: CGRect

        var body: some View {
            RoundedRectangle(cornerRadius: 3, style: .circular).fill(Color.accentColor.opacity(0.08)).strokeBorder(Color.accentColor, lineWidth: min(2, bounds.width / 2, bounds.height / 2)).frame(
                width: bounds.width, height: bounds.height
            ).position(x: bounds.midX, y: bounds.midY).layoutDirectionBehavior(.fixed).accessibilityHidden(true)
        }
    }

    private var panels: [NSScreen: SurfacePanel<Outline>] = [:]

    func show(_ quartzBounds: CGRect?, window: CGWindowID? = nil, requiringVisibleWindow: Bool = false) {
        let frame = quartzBounds.map { $0.applying(.quartzToAppKit) }
        let onScreen = window.flatMap { id in NSWindow.windowNumbers(options: .allApplications)?.contains(NSNumber(value: id)) } ?? !requiringVisibleWindow
        let placements: [(NSScreen, CGRect, CGRect)] =
            switch frame {
            case let frame? where onScreen && quartzBounds?.size.isPositiveFinite == true && frame.isFiniteNonEmpty:
                NSScreen.screens.filter { frame.intersects($0.frame) }.compactMap { screen in
                    let aligned = screen.backingAlignedRect(frame, options: .alignAllEdgesOutward)
                    let clip = aligned.intersection(screen.frame)
                    return switch clip {
                    case let rect where aligned.isFiniteNonEmpty && rect.isFiniteNonEmpty: (screen, aligned, rect)
                    default: nil
                    }
                }
            default: []
            }
        let visible = Dictionary(
            uniqueKeysWithValues: placements.map { screen, aligned, clip in
                let panel = panels[screen] ?? SurfacePanel(profile: .hudOverlay(), transitionConfiguration: .instant)
                panel.show(at: .frame(clip), referenceScreen: screen) { Outline(bounds: aligned.flippedTopLeft(in: clip)) }
                panel.panelWindow?.setAccessibilityElement(false)
                return (screen, panel)
            })
        panels.filter { visible[$0.key] == nil }.values.forEach { $0.dismiss(reason: .closed, animated: false) }
        panels = visible
    }

    func hide() { show(nil) }
}
