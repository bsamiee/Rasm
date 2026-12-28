public import AppKit
private import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

open class SurfacePanelWindow: NSPanel {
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
        let previous = frame.size
        super.setFrame(frameRect, display: flag)
        switch (frame.size, hasShadow) {
        case (previous, _), (_, false): break
        case (_, true): refreshShadow()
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
        case Key.Special.escape.codes.key: handleEscape { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) { handleEscape { super.cancelOperation(sender) } }

    @discardableResult func handleEscape(or forward: () -> Void = {}) -> Bool {
        switch (attachedSheet, firstResponder as? any NSTextInputClient, onEscapeKey) {
        case (nil, let editor, let consume?) where editor?.hasMarkedText() != true && consume(): return true
        default:
            forward()
            return false
        }
    }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where acceptsPress?(event) == false: return
        case .leftMouseDown where leavesTextInput(at: event.locationInWindow) && makeFirstResponder(nil): onClickOutsideTextInput?()
        default: break
        }
        super.sendEvent(event)
    }

    private func leavesTextInput(at point: NSPoint) -> Bool {
        switch (firstResponder, contentView) {
        case (let editor as NSTextView, let content?) where editor.isEditable && (unsafe editor.window) === self:
            let location = (unsafe content.superview)?.convert(point, from: nil) ?? point
            return editingRegion?.contains(content.topLeftPoint(content.convert(point, from: nil))) != true
                && content.hitTest(location).map { hit in
                    sequence(first: hit) { view in unsafe view.superview }.contains { view in view is any NSTextInputClient || (view as? NSTextField)?.isEditable == true }
                } != true
        default: return false
        }
    }

    func owns(_ candidate: NSWindow) -> Bool { sequence(first: candidate) { $0.sheetParent ?? $0.parent }.contains { $0 === self } }
}
