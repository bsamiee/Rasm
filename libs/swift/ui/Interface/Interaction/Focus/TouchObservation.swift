internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class TouchObservation: NSObject, NSGestureRecognizerDelegate {
    private let recognizer = NSGestureRecognizer()
    private let began: @MainActor (CGPoint) -> Void

    init(in window: NSWindow, _ began: @escaping @MainActor (_ locationInWindow: CGPoint) -> Void) {
        self.began = began
        super.init()
        recognizer.delegate = self
        window.contentView?.addGestureRecognizer(recognizer)
    }

    isolated deinit { recognizer.view?.removeGestureRecognizer(recognizer) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith _: NSEvent) -> Bool { false }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
        switch recognizer.view {
        case let view?: began(view.convert(touch.location(in: view), to: nil))
        case nil: ()
        }
        return false
    }
}
