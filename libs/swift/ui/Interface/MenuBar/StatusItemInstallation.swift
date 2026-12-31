internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class StatusItemInstallation {
    let item: NSStatusItem
    private var visibility: NSKeyValueObservation?
    private var window: WindowObservation?
    private var clicks: EventMonitor?
    private var tokens: [NotificationCenter.ObservationToken] = []
    private var updates: [Task<Void, Never>] = []
    private var popup: Task<Void, any Error>? { didSet { oldValue?.cancel() } }
    private var described: StatusItemDescription?

    init(_ item: NSStatusItem) { self.item = item }

    isolated deinit { stop() }

    var button: NSStatusBarButton? { item.button }

    var frame: CGRect? { button.flatMap { button in (unsafe button.window).map { window in window.convertToScreen(button.convert(button.bounds, to: nil)) } } }

    func contains(_ event: NSEvent) -> Bool {
        let window = unsafe button?.window
        return event.window == nil ? frame?.contains(event.screenLocation) == true : event.window === window
    }

    func stop() {
        exchange(&updates, with: []).forEach { $0.cancel() }
        (visibility, window, clicks, tokens, popup) = (nil, nil, nil, [], nil)
    }

    // --- [OBSERVATION]

    func followVisibility(_ changed: @escaping @MainActor (Bool) -> Void) {
        visibility = item.observe(\.isVisible, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { changed(self?.item.isVisible == true) } }
    }

    func followWindow(_ moved: @escaping @MainActor () -> Void) {
        let current = unsafe button?.window
        window =
            window?.observer.window === current
            ? window
            : current.map { window in
                WindowObservation(for: window) { event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: moved()
                    default: ()
                    }
                }
            }
    }

    func followClicks(_ handle: @escaping @MainActor (NSEvent) -> NSEvent?) { clicks = .local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handle) }

    func followMenus(began: @escaping @MainActor (NSMenu) -> Void, ended: @escaping @MainActor (NSMenu) -> Void, terminating: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { message in began(message.menu) },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { message in ended(message.menu) },
            center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { _ in terminating() }
        ]
    }

    func followLabel(_ redraws: AsyncStream<Void>, draw: @escaping @MainActor () -> Void, describing description: @escaping @MainActor () -> StatusItemDescription) {
        let descriptions = Observations(description)
        updates = [
            Task { @MainActor in await redraws.prefix { _ in !Task.isCancelled }.forEach { _ in draw() } },
            Task { @MainActor [weak self] in await descriptions.removeDuplicates().prefix { _ in !Task.isCancelled }.forEach { description in self?.describe(description) } }
        ]
    }

    // --- [APPEARANCE]

    private func describe(_ description: StatusItemDescription) {
        let previous = exchange(&described, with: description)
        let value = description.value.map { String(localized: $0) }
        button?.toolTip = description.help.map { String(localized: $0) }
        button?.setAccessibilityLabel(description.name.map { String(localized: $0) })
        button?.setAccessibilityValue(value)
        switch (button, previous) {
        case (let button?, let previous?) where previous.value.map({ String(localized: $0) }) != value: NSAccessibility.post(element: button, notification: .valueChanged)
        case (_, _): ()
        }
    }

    // --- [POPUP]

    func popUpLater(_ perform: @escaping @MainActor () -> Void) {
        popup = Task { @MainActor in
            try Task.checkCancellation()
            perform()
        }
    }
}
