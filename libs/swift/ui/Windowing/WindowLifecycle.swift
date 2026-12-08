public import AppKit
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

private struct WindowAttachment: ViewModifier {
    // --- [MODIFIER]

    @State private var delivery = Delivery()
    let action: @MainActor (NSWindow?) -> Void
    let onDetach: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        content.background {
            Reader(delivery: delivery, action: action, onDetach: onDetach).accessibilityHidden(true)
        }
    }

    // --- [ADAPTER]

    struct Reader: NSViewRepresentable {
        let delivery: Delivery
        let action: @MainActor (NSWindow?) -> Void
        let onDetach: (@MainActor () -> Void)?

        func makeNSView(context _: Context) -> AttachmentView {
            let view = AttachmentView()
            delivery.view?.depart()
            view.delivery = delivery
            delivery.action = action
            delivery.onDetach = onDetach
            delivery.view = view
            return view
        }

        func updateNSView(_ view: AttachmentView, context _: Context) {
            guard delivery.view === view else { return }
            delivery.action = action
            delivery.onDetach = onDetach
        }

        static func dismantleNSView(_ view: AttachmentView, coordinator _: ()) {
            view.depart()
            let delivery = view.delivery
            view.delivery = nil
            if let delivery, delivery.view === view { delivery.view = nil }
        }
    }

    final class AttachmentView: NSView {
        var delivery: Delivery?
        private var attached = false

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== (unsafe window) { depart() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attached = unsafe window != nil
            if let delivery, delivery.view === self { delivery.schedule() }
        }

        func depart() {
            guard attached else { return }
            attached = false
            delivery?.didDetach(self)
        }
    }

    // --- [DELIVERY]

    @MainActor final class Delivery {
        weak var view: AttachmentView? {
            didSet { schedule() }
        }
        var action: (@MainActor (NSWindow?) -> Void)?
        var onDetach: (@MainActor () -> Void)?
        private weak var deliveredWindow: NSWindow?
        private var wasAttached = false
        private var needsReattachment = false
        private var deliveryScheduled = false

        func didDetach(_ view: AttachmentView) {
            guard self.view === view, let onDetach else { return }
            needsReattachment = true
            onDetach()
        }

        func schedule() {
            guard !deliveryScheduled else { return }
            deliveryScheduled = true
            Task { @MainActor in
                deliveryScheduled = false
                let window = unsafe view?.window
                let callback = action
                let reattached = needsReattachment && window != nil
                needsReattachment = false
                if view == nil {
                    action = nil
                    onDetach = nil
                }
                guard reattached || window !== deliveredWindow || (window == nil && wasAttached) else { return }
                deliveredWindow = window
                wasAttached = window != nil
                callback?(window)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    @MainActor
    public func onContainingWindowChange(_ action: @escaping @MainActor (NSWindow?) -> Void) -> some View {
        modifier(WindowAttachment(action: action, onDetach: nil))
    }

    @MainActor
    package func onContainingWindowChange(
        onDetach: @escaping @MainActor () -> Void,
        _ action: @escaping @MainActor (NSWindow?) -> Void,
    ) -> some View {
        modifier(WindowAttachment(action: action, onDetach: onDetach))
    }
}
