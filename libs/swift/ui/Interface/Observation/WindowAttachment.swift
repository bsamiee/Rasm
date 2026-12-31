public import AppKit
internal import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class WindowAttachment {
    private(set) var observation: WindowObservation?
    private var published: UUID?

    @ObservationIgnored private var live: UUID?
    @ObservationIgnored private var turn: Task<Void, Never>?
    @ObservationIgnored fileprivate weak var host: WindowAttachmentView.Host? {
        didSet {
            oldValue?.attachment = nil
            host?.attachment = self
            schedule()
        }
    }
    @ObservationIgnored fileprivate var onChange: (@MainActor (NSWindow?) -> Void)?
    @ObservationIgnored fileprivate var onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    var id: UUID? { published == live && observation?.observer.window != nil ? published : nil }

    var window: NSWindow? { id.flatMap { _ in observation?.observer.window } }

    fileprivate func schedule() {
        live = nil
        turn = turn ?? Task { @MainActor [weak self] in self?.attach() }
    }

    private func attach() {
        let window = unsafe host?.window
        turn = nil
        observation = window.map { window in WindowObservation(for: window) { [weak self] event, state in self?.receive(event, state) } }
        show(window)
    }

    private func show(_ window: NSWindow?) {
        live = window.map { _ in UUID() }
        published = live
        onChange?(window)
    }

    private func receive(_ event: WindowEvent, _ state: WindowState) {
        let (current, isShown) = (observation, live != nil)
        live = event == .willClose ? nil : live
        let deliver = turn == nil ? onEvent : nil
        deliver?(event, state)
        switch event {
        case _ where turn != nil || observation !== current: ()
        case .willClose where live == nil: show(nil)
        case _ where !isShown && event.reveals(state): show(current?.observer.window)
        default: ()
        }
    }
}

struct WindowActivity: ViewModifier {
    let observer: WindowObserver?

    func body(content: Content) -> some View { content.renderActivity(observer?.visibility.isEffectivelyVisible == false ? .paused : .active) }
}

private struct WindowAttachmentView: NSViewRepresentable {
    final class Host: NSView {
        weak var attachment: WindowAttachment?

        override var intrinsicContentSize: NSSize { .zero }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            switch attachment {
            case let owner? where (unsafe window) !== owner.observation?.observer.window: owner.schedule()
            case .some, nil: ()
            }
        }
    }

    let attachment: WindowAttachment
    let onChange: (@MainActor (NSWindow?) -> Void)?
    let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    func makeNSView(context _: Context) -> Host {
        let host = Host()
        host.isHidden = true
        attachment.host = host
        return host
    }

    func updateNSView(_ view: Host, context _: Context) {
        view.attachment?.onChange = onChange
        view.attachment?.onEvent = onEvent
    }

    static func dismantleNSView(_ view: Host, coordinator _: ()) { view.attachment?.host = nil }
}

private struct WindowObserverModifier: ViewModifier {
    let onChange: (@MainActor (NSWindow?) -> Void)?
    let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    @Environment(\.windowObserver) private var inherited

    @State private var attachment = WindowAttachment()

    func body(content: Content) -> some View {
        let observer = attachment.observation?.observer ?? inherited
        return content.environment(attachment).environment(\.windowObserver, observer).modifier(WindowActivity(observer: observer)).background {
            WindowAttachmentView(attachment: attachment, onChange: onChange, onEvent: onEvent).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func observeWindow(onEvent: (@MainActor (WindowEvent, WindowState) -> Void)? = nil, onChange: (@MainActor (NSWindow?) -> Void)? = nil) -> some View {
        modifier(WindowObserverModifier(onChange: onChange, onEvent: onEvent))
    }
}
