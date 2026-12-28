internal import AccessibilityControl
internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum WindowOwner {
    case independent
    case unresolved
    case failed(AccessibilityError)
    case window(Element)

    var element: Element? {
        switch self {
        case .window(let element): element
        default: nil
        }
    }

    var isOutsideWindow: Bool {
        switch self {
        case .independent: true
        default: false
        }
    }

    var issue: String? {
        switch self {
        case .failed(let error): "Unable to resolve containing window · \(error.cause)"
        default: nil
        }
    }

    static func read(for element: Element, timeout: Duration) async -> Self {
        do throws(AccessibilityError) {
            let (role, window) = try await element.observations(\.role, \.window, timeout: timeout)
            switch (role, window) {
            case (.success(.window), _): return .window(element)
            case (_, .success(let owner)): return .window(owner)
            case (.success(.application), _), (.success(.menuBar), _): return .independent
            case (.success, .failure(let error)) where error.cause == .null: return .independent
            case (.success(let role), .failure(let error)) where error.isAbsent && [.menu, .menuItem].contains(role): return .independent
            case (_, .failure(let error)) where error.isAbsent: return .unresolved
            case (_, .failure(let error)): return .failed(error)
            }
        } catch { return .failed(error) }
    }
}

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

    func show(_ quartzBounds: CGRect?, window: CGWindowID? = nil, outsideWindow: Bool = false) {
        let frame = quartzBounds.map { $0.applying(.quartzToAppKit) }
        let onScreen = window.map { id in NSWindow.windowNumbers(options: .allApplications)?.contains(NSNumber(value: id)) == true } ?? outsideWindow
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
