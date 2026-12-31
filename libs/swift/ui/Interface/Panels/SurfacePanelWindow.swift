public import AppKit
package import Foundation
private import Keyboard
package import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

open class SurfacePanelWindow: NSPanel {
    enum EscapeOwner: Int { case recording, contact, pointerLock }

    private struct EscapeClaim {
        weak var monitor: EventMonitor?
        let owner: EscapeOwner
        let accepts: @MainActor (NSEvent) -> Bool
    }

    private struct EscapeTarget: Equatable {
        let responder: ObjectIdentifier?
        let trap: ObjectIdentifier?
        let action: Reference<@MainActor () -> Bool>?
    }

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
    private var escapeClaims: [EscapeClaim] = []
    private var focusedEscape: (owner: UUID, action: Reference<@MainActor () -> Bool>)?

    public override var canBecomeKey: Bool { allowsKeyFocus }

    public override var canBecomeMain: Bool { allowsMainFocus }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect }

    public override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        let previous = frame.size
        super.setFrame(frameRect, display: flag)
        switch frame.size {
        case previous: ()
        default: refreshShadow()
        }
    }

    open func glassChanged(to _: NSGlassEffectView?) {}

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

    // --- [ESCAPE]

    private var defersEscape: Bool { attachedSheet != nil || hasMarkedText }

    private var isEditingText: Bool { (firstResponder as? NSTextView)?.isEditable == true || (firstResponder as? NSControl)?.currentEditor() != nil }

    private var escapeTarget: EscapeTarget? {
        let trap = FocusModalityTracker.attached(to: self)?.activeTrap(in: self)
        let isReached = trap.map { root in FocusTrap.containsResponder(firstResponder, inside: root) } != false
        return defersEscape || isEditingText
            ? nil : EscapeTarget(responder: firstResponder.map(ObjectIdentifier.init), trap: trap.map(ObjectIdentifier.init), action: isReached ? focusedEscape?.action : nil)
    }

    func registerEscapeMonitor(_ monitor: EventMonitor, for owner: EscapeOwner, accepting accepts: @escaping @MainActor (NSEvent) -> Bool) {
        escapeClaims = (escapeClaims.filter { claim in claim.monitor !== monitor } + [EscapeClaim(monitor: monitor, owner: owner, accepts: accepts)]).filter { claim in claim.monitor?.isActive == true
        }
    }

    private func claimant(of event: NSEvent) -> EventMonitor? {
        escapeClaims.reversed().lazy.filter { claim in claim.monitor?.isActive == true && claim.accepts(event) }.min { first, second in first.owner.rawValue < second.owner.rawValue }?.monitor
    }

    func acceptsEscape(_ event: NSEvent, for monitor: EventMonitor) -> Bool { !defersEscape && !isEditingText && claimant(of: event) === monitor }

    package func setEscapeAction(_ action: (@MainActor () -> Bool)?, for owner: UUID) {
        focusedEscape = action.map { action in (owner, Reference(action)) } ?? (focusedEscape?.owner == owner ? nil : focusedEscape)
    }

    func retireEscapeActions() { (focusedEscape, escapeClaims) = (nil, []) }

    func handleMonitoredEscape(_ event: NSEvent, while isCurrent: () -> Bool) -> Bool {
        let reached = isCurrent() && event.isUnmodified && claimant(of: event) == nil ? escapeTarget : nil
        return reached.map { target in
            let isHandled = target.action?.value() == true
            switch escapeTarget {
            case target where !isHandled && isCurrent(): handleEscape()
            case .some, nil: ()
            }
            return true
        } ?? false
    }

    public override func keyDown(with event: NSEvent) {
        switch CGKeyCode(event.keyCode) {
        case Key.Special.escape.codes.key where event.isUnmodified: handleEscape { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) { handleEscape { super.cancelOperation(sender) } }

    func handleEscape(or forward: () -> Void = {}) {
        switch onEscapeKey {
        case let consume? where !defersEscape && consume(): ()
        case .some, nil: forward()
        }
    }

    // --- [PRESS]

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where acceptsPress?(event) == false: return
        case .leftMouseDown where leavesTextInput(at: event.locationInWindow) && makeFirstResponder(nil): onClickOutsideTextInput?()
        default: ()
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

@MainActor private final class EscapeSlot {
    private let owner = UUID()
    private weak var panel: SurfacePanelWindow?
    var action: (@MainActor () -> Bool)? { didSet { register() } }

    private func register() { panel?.setEscapeAction(action, for: owner) }

    func receive(_ event: WindowEvent) {
        switch event {
        case .becameKey: register()
        default: ()
        }
    }

    func move(to window: NSWindow?) {
        panel?.setEscapeAction(nil, for: owner)
        panel = window as? SurfacePanelWindow
        register()
    }
}

private struct EscapeActionModifier: ViewModifier {
    let action: Reference<@MainActor () -> Bool>?

    @State private var slot = EscapeSlot()

    func body(content: Content) -> some View {
        content.background { Color.clear.observeWindow(onEvent: { event, _ in slot.receive(event) }, onChange: { window in slot.move(to: window) }).allowsHitTesting(false).accessibilityHidden(true) }
            .onAppear { slot.action = action?.value }.onChange(of: action) { _, next in slot.action = next?.value }.onDisappear { slot.action = nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSEvent { fileprivate var isUnmodified: Bool { modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) } }

extension View { package func escapeAction(_ action: (@MainActor () -> Bool)?) -> some View { modifier(EscapeActionModifier(action: action.map(Reference.init))) } }
