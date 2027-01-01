internal import AppKit
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor struct PanelReturn {
    private weak var window: NSWindow?
    private weak var responder: NSView?
    private(set) var application: NSRunningApplication?

    mutating func capture(_ owner: NSWindow?) { (window, responder) = window == nil ? (owner, FocusRestoreStack.unwrapResponder(owner?.firstResponder)) : (window, responder) }
    mutating func inherit(_ previous: NSRunningApplication?) { application = application ?? previous }

    func perform(from panel: SurfacePanelWindow?, reason: DismissReason, activate: (NSRunningApplication) -> Void) {
        let activation = panel.flatMap { panel in application.flatMap { application in isOwed(by: panel, reason: reason, to: application) ? application : nil } }
        let owner = panel.flatMap { panel in window.flatMap { owner in accepts(owner, from: panel, reason: reason) ? owner : nil } }
        owner?.makeKey()
        switch (owner, responder) {
        case (let owner?, let view?) where FocusRestoreStack.canRestore(view, in: owner): owner.makeFirstResponder(view)
        case (_, _): ()
        }
        switch (activation, owner?.isKeyWindow == true ? (owner as? SurfacePanelWindow)?.inheritActivation : nil) {
        case (let application?, let inherit?): inherit(application)
        case (let application?, nil): activate(application)
        case (nil, _): ()
        }
    }

    private func accepts(_ owner: NSWindow, from panel: SurfacePanelWindow, reason: DismissReason) -> Bool {
        (reason == .programmatic || reason == .escape) && panel.isKeyWindow && owner.isVisible && owner.canBecomeKey && owner.isOnActiveSpace && !owner.ignoresMouseEvents && owner.attachedSheet == nil
    }

    private func isOwed(by panel: SurfacePanelWindow, reason: DismissReason, to application: NSRunningApplication) -> Bool {
        let own = ProcessInfo.processInfo.processIdentifier
        return switch reason {
        case .outsideClick, .resignedKey: false
        case .programmatic, .escape, .backdrop, .gesture, .closed:
            NSWorkspace.shared.frontmostApplication?.processIdentifier == own && (NSApp.keyWindow == nil || NSApp.keyWindow === panel) && panel.isOnActiveSpace && application.processIdentifier != own
                && !application.isTerminated
        }
    }
}

@MainActor struct PanelAnchorWatch {
    private weak var view: NSView?
    private let clips: [ObjectIdentifier]
    private let observation: WindowObservation?
    private let frame: NotificationCenter.ObservationToken
    private let scrolls: [NotificationCenter.ObservationToken]

    init(_ anchor: NSView, retaining previous: Self?, moved: @escaping @MainActor () -> Void, closed: @escaping @MainActor () -> Void) {
        let window = unsafe anchor.window
        let enclosing = anchor.ancestry.compactMap { $0 as? NSClipView }
        let clips = enclosing.map(ObjectIdentifier.init)
        switch previous {
        case let previous? where previous.view === anchor && previous.observation?.observer.window === window && previous.clips == clips:
            self = previous
            return
        default: (view, self.clips) = (anchor, clips)
        }
        observation = window.map { window in
            WindowObservation(for: window) { [weak anchor, weak window] event, _ in
                switch event {
                case .willClose where (unsafe anchor?.window) === window: closed()
                case .willClose: moved()
                case .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: moved()
                default: ()
                }
            }
        }
        frame = anchor.observeFrame(moved)
        scrolls = enclosing.map { clip in
            clip.postsBoundsChangedNotifications = true
            return NotificationCenter.default.addObserver(of: clip as NSView, for: .boundsDidChange) { _ in moved() }
        }
    }
}

@MainActor final class PanelInput {
    private var mask: NSEvent.EventTypeMask = []
    private var monitors: [EventMonitor] = []
    private var focusLoss: NotificationCenter.ObservationToken?
    private var check: Task<Void, any Error>?

    isolated deinit { check?.cancel() }

    func follow(_ mask: NSEvent.EventTypeMask, followsFocus: Bool, tracking track: @escaping @MainActor (NSEvent) -> Void, resigned: @escaping @MainActor (NSWindow) -> Void) {
        switch mask {
        case self.mask: ()
        default: (self.mask, monitors) = (mask, EventMonitor.everywhere(matching: mask, track))
        }
        switch focusLoss {
        case nil where followsFocus: focusLoss = NotificationCenter.default.addObserver(for: NSWindow.DidResignKeyMessage.self) { message in resigned(message.window) }
        case .some where !followsFocus:
            focusLoss = nil
            keepFocus()
        case .some, nil: ()
        }
    }

    func checkFocus(_ perform: @escaping @MainActor () -> Void) {
        check?.cancel()
        check = Task.queued(perform)
    }

    func keepFocus() { check.take()?.cancel() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSEvent { @MainActor var screenLocation: CGPoint { window?.convertPoint(toScreen: locationInWindow) ?? locationInWindow } }

extension EventMonitor {
    static func everywhere(matching mask: NSEvent.EventTypeMask, _ handle: @escaping @MainActor (NSEvent) -> Void) -> [EventMonitor] {
        mask.isEmpty
            ? []
            : [
                .global(matching: mask, handle),
                .local(matching: mask) { event in
                    handle(event)
                    return event
                }
            ]
    }
}
