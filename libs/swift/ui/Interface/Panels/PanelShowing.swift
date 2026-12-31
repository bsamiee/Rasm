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

@MainActor final class PanelAnchorWatch {
    private weak var view: NSView?
    private weak var window: NSWindow?
    private let clips: [ObjectIdentifier]
    private let observation: WindowObservation
    private let frame: NotificationCenter.ObservationToken
    private let scrolls: [NotificationCenter.ObservationToken]

    init(_ view: NSView, in window: NSWindow, moved: @escaping @MainActor () -> Void) {
        let enclosing = Self.clips(around: view)
        (self.view, self.window, clips) = (view, window, enclosing.map(ObjectIdentifier.init))
        observation = WindowObservation(for: window) { event, _ in
            switch event {
            case .moved, .resized, .changedScreen, .changedBackingProperties: moved()
            default: ()
            }
        }
        view.postsFrameChangedNotifications = true
        frame = NotificationCenter.default.addObserver(of: view, for: NSView.FrameDidChangeMessage.self) { _ in moved() }
        scrolls = enclosing.map { clip in
            clip.postsBoundsChangedNotifications = true
            return NotificationCenter.default.addObserver(of: clip as NSView, for: .boundsDidChange) { _ in moved() }
        }
    }

    func follows(_ anchor: NSView?) -> Bool { anchor.map { anchor in anchor === view && (unsafe anchor.window) === window && Self.clips(around: anchor).map(ObjectIdentifier.init) == clips } == true }

    private static func clips(around view: NSView) -> [NSClipView] { sequence(first: view) { view in unsafe view.superview }.compactMap { $0 as? NSClipView } }
}

@MainActor final class PanelInput {
    private let monitors: [EventMonitor]
    private let focusLoss: NotificationCenter.ObservationToken
    private var check: Task<Void, any Error>?

    init(_ monitors: [EventMonitor], resigned: @escaping @MainActor (NSWindow) -> Void) {
        self.monitors = monitors
        focusLoss = NotificationCenter.default.addObserver(for: NSWindow.DidResignKeyMessage.self) { message in resigned(message.window) }
    }

    isolated deinit { check?.cancel() }

    func checkFocus(_ perform: @escaping @MainActor () -> Void) {
        check?.cancel()
        check = Task { @MainActor in
            try Task.checkCancellation()
            perform()
        }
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
