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
        owner?.restoreResponder(responder)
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
        let clips = anchor.ancestry.compactMap { $0 as? NSClipView }
        self = previous.flatMap { $0.follows(anchor, through: clips) ? $0 : nil } ?? Self(anchor, through: clips, moved: moved, closed: closed)
    }

    private init(_ anchor: NSView, through clips: [NSClipView], moved: @escaping @MainActor () -> Void, closed: @escaping @MainActor () -> Void) {
        (view, self.clips) = (anchor, clips.map(ObjectIdentifier.init))
        observation = (unsafe anchor.window).map { window in
            WindowObservation(for: window) { [weak anchor, weak window] event, _ in
                let respond: (@MainActor () -> Void)? =
                    switch event {
                    case .willClose where (unsafe anchor?.window) === window: closed
                    case .willClose, .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: moved
                    case .stateChanged, .becameKey, .resignedKey, .becameMain, .resignedMain, .willMove, .liveResizeBegan, .liveResizeEnded, .changedOcclusion, .willMiniaturize, .miniaturized,
                        .deminiaturized, .willEnterFullScreen, .enteredFullScreen, .exitedFullScreen, .willBeginSheet, .didEndSheet, .applicationActivated, .willResignActive, .applicationDeactivated,
                        .activeSpaceChanged:
                        nil
                    }
                respond?()
            }
        }
        frame = anchor.observeFrame(moved)
        scrolls = clips.map { clip in
            clip.postsBoundsChangedNotifications = true
            return NotificationCenter.default.addObserver(of: clip as NSView, for: .boundsDidChange) { _ in moved() }
        }
    }

    private func follows(_ anchor: NSView, through clips: [NSClipView]) -> Bool {
        view === anchor && observation?.observer.window === (unsafe anchor.window) && self.clips == clips.map(ObjectIdentifier.init)
    }
}

@MainActor final class PanelInput {
    @MainActor private final class FocusLoss {
        private let token: NotificationCenter.ObservationToken
        var check: Task<Void, any Error>? { didSet { oldValue?.cancel() } }

        init(_ resigned: @escaping @MainActor (NSWindow) -> Void) { token = NotificationCenter.default.addObserver(for: NSWindow.DidResignKeyMessage.self) { message in resigned(message.window) } }

        isolated deinit { check?.cancel() }
    }

    private var mask: NSEvent.EventTypeMask = []
    private var monitors: [EventMonitor] = []
    private var focusLoss: FocusLoss?

    func follow(_ mask: NSEvent.EventTypeMask, followsFocus: Bool, tracking track: @escaping @MainActor (NSEvent) -> Void, resigned: @escaping @MainActor (NSWindow) -> Void) {
        monitors = mask == self.mask ? monitors : EventMonitor.everywhere(matching: mask, track)
        self.mask = mask
        focusLoss = followsFocus ? focusLoss ?? FocusLoss(resigned) : nil
    }

    func checkFocus(_ perform: @escaping @MainActor () -> Void) { focusLoss?.check = Task.queued(perform) }

    func keepFocus() { focusLoss?.check = nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSWindow {
    @discardableResult func restoreResponder(_ view: NSView?, requiringKey requiresKey: Bool = true) -> Bool {
        view.map { view in FocusRestoreStack.canRestore(view, in: self, requireKeyWindow: requiresKey) && (FocusRestoreStack.unwrapResponder(firstResponder) === view || makeFirstResponder(view)) }
            ?? false
    }
}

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
