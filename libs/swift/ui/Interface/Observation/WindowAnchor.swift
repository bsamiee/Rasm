public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct WindowAnchor: NSViewRepresentable {
    final class Anchor: NSView {
        var changed: (@MainActor (NSView, NSWindow?) -> Void)?
        var followsLayout = true

        override var isFlipped: Bool { true }

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func viewDidHide() {
            super.viewDidHide()
            report()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            report()
        }

        override func setFrameOrigin(_ origin: NSPoint) {
            super.setFrameOrigin(origin)
            report(layout: true)
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            report(layout: true)
        }

        override func layout() {
            super.layout()
            report(layout: true)
        }

        func report(layout: Bool = false) { (layout && !followsLayout ? nil : changed)?(self, isHiddenOrHasHiddenAncestor ? nil : (unsafe window)) }
    }

    let followsLayout: Bool
    let changed: @MainActor (NSView, NSWindow?) -> Void

    func makeNSView(context _: Context) -> Anchor { Anchor(frame: .zero) }

    func updateNSView(_ view: Anchor, context _: Context) {
        view.followsLayout = followsLayout
        view.changed = changed
        view.report()
    }

    static func dismantleNSView(_ view: Anchor, coordinator _: Void) { view.changed.take()?(view, nil) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func windowAnchor(followsLayout: Bool = true, _ changed: @escaping @MainActor (NSView, NSWindow?) -> Void) -> some View {
        background { WindowAnchor(followsLayout: followsLayout, changed: changed).allowsHitTesting(false).accessibilityHidden(true) }
    }
}
