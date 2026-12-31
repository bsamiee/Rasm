internal import AppKit
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class PanelMount<Content: View> {
    let window: SurfacePanelWindow
    let observer: WindowObserver
    let input: FocusModalityTracker
    private let box: PanelContentBox<Content>
    private let hosting: RegionHostingView<PanelRootView<Content>>
    private let shell: PanelShell
    private var observation: WindowObservation?
    private(set) var receiver: PanelDropReceiver?

    init(_ window: SurfacePanelWindow, box: PanelContentBox<Content>, root: (WindowObserver) -> PanelRootView<Content>, allowing hitRegion: @escaping @MainActor (CGPoint, CGRect) -> Bool) {
        (window.isReleasedWhenClosed, window.isOpaque, window.backgroundColor, window.animationBehavior, window.constrainsToVisibleFrame) = (false, false, .clear, .none, false)
        let (chrome, native) = box.chrome(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        (self.window, self.box, observer, input) = (window, box, .observing(window), .for(window))
        hosting = RegionHostingView(rootView: root(observer))
        hosting.hitRegion = hitRegion
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.autoresizingMask = [.width, .height]
        var untinted = chrome
        untinted.tint = nil
        shell = PanelShell(chrome: untinted, isNative: native != nil, hosting: hosting)
        shell.onCornersChange = { [weak box] corners in box?.corners = corners }
        window.contentView = shell
        observer.synchronize()
    }

    func observe(_ receive: @escaping @MainActor (WindowEvent) -> Void) { observation = WindowObservation(observer) { event, _ in receive(event) } }

    // --- [MEASURING]

    var idealSize: CGSize { hosting.intrinsicContentSize }

    var availableSize: CGSize? {
        get { hosting.rootView.availableSize }
        set {
            switch newValue {
            case hosting.rootView.availableSize: ()
            default: hosting.rootView.availableSize = newValue
            }
        }
    }

    // --- [CONFIGURING]

    func configure(for profile: PanelProfile, ignoringPointer ignoresPointer: Bool) {
        window.styleMask = window.styleMask == profile.styleMask ? window.styleMask : profile.styleMask
        window.level = profile.level
        window.collectionBehavior = profile.collectionPolicy
        window.allowsKeyFocus = profile.keyFocus != .never
        window.becomesKeyOnlyIfNeeded = profile.keyFocus != .whenShown
        window.allowsMainFocus = profile.allowsMainWindow
        self.ignoresPointer = ignoresPointer
        window.hidesOnDeactivate = profile.hidesOnDeactivate
        window.worksWhenModal = profile.worksWhenModal
        window.allowsToolTipsWhenApplicationIsInactive = profile.allowsInactiveToolTips
        window.acceptsMouseMovedEvents = profile.prefersMouseMovedEvents
        window.hasShadow = profile.chrome.hasShadow
        hosting.acceptsFirstMouseClick = profile.usesFirstMouse
    }

    func apply(_ chrome: PanelChromeConfiguration, isNative: Bool) {
        switch (shell.chrome, shell.glass != nil) {
        case (chrome, isNative): ()
        case (_, _):
            shell.apply(chrome, isNative: isNative)
            observer.synchronize()
            window.refreshShadow()
        }
    }

    func install(_ handling: PanelDropReceiver.Handling, for types: [NSPasteboard.PasteboardType], creating create: (CGRect) -> PanelDropReceiver) {
        let current = receiver ?? create(shell.bounds)
        receiver = current
        shell.addSubview(current, positioned: .above, relativeTo: nil)
        current.install(handling, for: types)
    }

    // --- [POINTER]

    var ignoresPointer: Bool {
        get { window.ignoresMouseEvents }
        set {
            switch newValue {
            case window.ignoresMouseEvents: ()
            default: window.ignoresMouseEvents = newValue
            }
        }
    }

    func admitPointer(where admits: (CGPoint, CGRect) -> Bool) {
        let point = NSEvent.mouseLocation
        let local = hosting.topLeftPoint(hosting.convert(window.convertPoint(fromScreen: point), from: nil))
        ignoresPointer = !window.frame.contains(point) || !admits(local, CGRect(origin: .zero, size: hosting.bounds.size))
    }

    // --- [ENDING]

    func dismissSheet() {
        switch window.attachedSheet {
        case let sheet?: window.endSheet(sheet, returnCode: .abort)
        case nil: ()
        }
    }

    func retire() {
        observation = nil
        receiver?.finishDrag()
        (window.onLayout, window.onClickOutsideTextInput, window.inheritActivation, window.acceptsPress, window.onEscapeKey) = (nil, nil, nil, nil, nil)
        window.retireEscapeActions()
        shell.onCornersChange = nil
        shell.detachContent()
    }
}
