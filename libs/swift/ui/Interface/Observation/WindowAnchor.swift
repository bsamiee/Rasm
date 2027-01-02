public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct WindowAnchor: NSViewRepresentable {
    final class Anchor: NSView {
        var changed: (@MainActor (NSView, NSWindow?) -> Void)?
        var onLayout: (@MainActor (NSView, NSWindow?) -> Void)?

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
            onLayout?(self, visibleWindow)
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            onLayout?(self, visibleWindow)
        }

        override func layout() {
            super.layout()
            onLayout?(self, visibleWindow)
        }

        private var visibleWindow: NSWindow? { isHiddenOrHasHiddenAncestor ? nil : (unsafe window) }
        func report() { changed?(self, visibleWindow) }
    }

    let followsLayout: Bool
    let changed: @MainActor (NSView, NSWindow?) -> Void

    func makeNSView(context _: Context) -> Anchor { Anchor(frame: .zero) }

    func updateNSView(_ view: Anchor, context _: Context) {
        view.onLayout = followsLayout ? changed : nil
        view.changed = changed
        view.report()
    }

    static func dismantleNSView(_ view: Anchor, coordinator _: Void) {
        view.onLayout = nil
        view.changed.take()?(view, nil)
    }
}

private struct VisibleFrame: View {
    @Environment(\.windowObserver) private var observer
    let changed: @MainActor (CGRect?) -> Void

    var body: some View {
        let panel = observer?.visibility.isEffectivelyVisible == false ? CGRect.null : observer?.frame
        GeometryReader { geometry in
            let viewport = geometry.bounds(of: .scrollView) ?? .infinite
            WindowAnchor(followsLayout: true) { view, window in
                let visible = view.visibleRect.intersection(viewport)
                let frame = visible.isEmpty ? nil : window.map { host in host.convertToScreen(view.convert(visible, to: nil)).intersection(panel ?? host.frame) }
                changed(frame.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onScreenFrameChange(_ changed: @escaping @MainActor (CGRect?) -> Void) -> some View { background { VisibleFrame(changed: changed).allowsHitTesting(false).accessibilityHidden(true) } }

    public func windowAnchor(followsLayout: Bool = true, _ changed: @escaping @MainActor (NSView, NSWindow?) -> Void) -> some View {
        background { WindowAnchor(followsLayout: followsLayout, changed: changed).allowsHitTesting(false).accessibilityHidden(true) }
    }
}
