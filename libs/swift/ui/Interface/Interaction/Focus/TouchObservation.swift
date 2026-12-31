internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class TouchObservation: NSObject, NSGestureRecognizerDelegate {
    private let recognizer = NSGestureRecognizer()
    private let began: @MainActor (CGPoint) -> Void
    private var attachment: NSKeyValueObservation?

    init(in window: NSWindow, _ began: @escaping @MainActor (_ locationInWindow: CGPoint) -> Void) {
        self.began = began
        super.init()
        recognizer.delegate = self
        recognizer.allowedTouchTypes = .direct
        attachment = window.observe(\.contentView, options: .initial) { [weak self] window, _ in MainActor.assumeIsolated { self?.attach(to: window.contentView) } }
    }

    isolated deinit { attach(to: nil) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith _: NSEvent) -> Bool { false }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
        recognizer.view.map { view in began(view.convert(touch.location(in: view), to: nil)) }
        return false
    }

    private func attach(to view: NSView?) {
        recognizer.view?.removeGestureRecognizer(recognizer)
        view?.addGestureRecognizer(recognizer)
    }
}
