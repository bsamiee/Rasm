public import AppKit
private import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

open class SurfacePanelWindow: NSPanel {
    private enum CancellationDisposition { case handled, forward }

    public var allowsKeyFocus = true
    public var allowsMainFocus = false
    public var constrainsToVisibleFrame = true
    public var onEscapeKey: (@MainActor () -> Bool)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?
    var inheritActivation: (@MainActor (NSRunningApplication) -> Void)?
    var onLayout: (@MainActor () -> Void)?
    var acceptsPress: (@MainActor (NSEvent) -> Bool)?
    var editingRegion: CGRect?
    private var shadowRefresh: Task<Void, Never>?

    public override var canBecomeKey: Bool { allowsKeyFocus }

    public override var canBecomeMain: Bool { allowsMainFocus }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect }

    public override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        let isResized = hasShadow && frameRect.size != frame.size
        super.setFrame(frameRect, display: flag)
        switch isResized {
        case true: refreshShadow()
        case false: break
        }
    }

    func refreshShadow() {
        shadowRefresh =
            shadowRefresh
            ?? Task { [weak self] in
                self?.shadowRefresh = nil
                self?.invalidateShadow()
            }
    }

    public override func layoutIfNeeded() {
        onLayout?()
        super.layoutIfNeeded()
    }

    public override func keyDown(with event: NSEvent) {
        switch CGKeyCode(event.keyCode) {
        case Key.Special.escape.codes.key where cancellationDisposition() == .handled: break
        default: super.keyDown(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        switch cancellationDisposition() {
        case .handled: break
        case .forward: super.cancelOperation(sender)
        }
    }

    func handleEscape() -> Bool { cancellationDisposition() == .handled }

    private func cancellationDisposition() -> CancellationDisposition {
        attachedSheet == nil && (firstResponder as? any NSTextInputClient)?.hasMarkedText() != true && onEscapeKey?() == true ? .handled : .forward
    }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where acceptsPress?(event) == false: break
        default: deliver(event)
        }
    }

    private func deliver(_ event: NSEvent) {
        switch (event.type, firstResponder, contentView) {
        case (.leftMouseDown, let editor as NSTextView, let content?)
        where editor.isEditable && (unsafe editor.window) === self && editingRegion?.contains(content.topLeftPoint(content.convert(event.locationInWindow, from: nil))) != true:
            let location = (unsafe content.superview)?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            let textInput = content.hitTest(location).flatMap { hit in
                sequence(first: hit) { view in unsafe view.superview }.first { view in view is any NSTextInputClient || (view as? NSTextField)?.isEditable == true }
            }
            switch textInput {
            case nil where makeFirstResponder(nil): onClickOutsideTextInput?()
            default: break
            }
        default: break
        }
        super.sendEvent(event)
    }

    func owns(_ candidate: NSWindow) -> Bool { sequence(first: candidate) { $0.sheetParent ?? $0.parent }.contains { $0 === self } }
}
