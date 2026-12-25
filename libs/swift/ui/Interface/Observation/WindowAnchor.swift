internal import AppKit
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct WindowAnchor: NSViewRepresentable {
    final class Anchor: NSView {
        var changed: (@MainActor (NSView, NSWindow?) -> Void)?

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

        override func layout() {
            super.layout()
            report()
        }

        func report() { changed?(self, isHiddenOrHasHiddenAncestor ? nil : (unsafe window)) }
    }

    let changed: @MainActor (NSView, NSWindow?) -> Void

    func makeNSView(context _: Context) -> Anchor { Anchor(frame: .zero) }

    func updateNSView(_ view: Anchor, context _: Context) {
        view.changed = changed
        view.report()
    }

    static func dismantleNSView(_ view: Anchor, coordinator _: Void) { view.changed.take()?(view, nil) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func windowAnchor(_ changed: @escaping @MainActor (NSView, NSWindow?) -> Void) -> some View { background { WindowAnchor(changed: changed).allowsHitTesting(false).accessibilityHidden(true) } }
}
