private import AccessibilityControl
private import AppKit
private import Applications
private import AsyncAlgorithms
private import CDarwin.IOMessage
private import Concurrency
internal import CoreGraphics
private import Desktop
private import Files
private import Foundation
private import Host
internal import InputMapping
private import Keyboard
private import Observation
private import Synchronization
private import Tagged
private import Trackpad
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated final class InputContextSource: Sendable {
    private struct State {
        var profiles = Profiles()
        var displays: [Desktop.Display] = []
        var surfaces: [(frame: CGRect, titleEnd: CGFloat)] = []

        func region(at point: CGPoint, on screen: Desktop.Display?) -> WindowRegion? {
            switch screen {
            case let display? where display.notch?.contains(point) == true: .notch
            case let display? where point.y < display.usableBounds.minY: .menuBar
            case let display? where !display.usableBounds.contains(point): .dock
            case .some: surfaces.first { $0.frame.contains(point) }.map { point.y < $0.titleEnd ? .titleBar : .content }
            case nil: nil
            }
        }
    }

    private let state = Mutex(State())

    func update(_ profiles: Profiles) { state.withLock { $0.profiles = profiles } }

    func update(_ desktop: DesktopSnapshot, titleHeight: CGFloat) {
        let windows = desktop.windows.lazy.filter { !$0.isHidden && !$0.isMinimized && $0.opacity > 0 }.sorted(using: KeyPathComparator(\.stackingOrder))
        let surfaces = windows.map { (frame: $0.frame, titleEnd: $0.frame.minY + ($0.isFullscreen ? 0 : titleHeight)) }
        state.withLock { ($0.displays, $0.surfaces) = (desktop.displays, surfaces) }
    }

    func located(_ event: PhysicalEvent, in context: RuleContext) -> RuleContext {
        state.withLock { current in
            let place = event.location.map { point in (point: point, screen: current.displays.display(at: point)) }
            var located = context
            located.milliseconds = Int64(Date.now.timeIntervalSince1970 * 1000)
            located.profile = event.device.flatMap { current.profiles.profile(for: Device.ID(rawValue: $0))?.rawValue }
            located.display = place.map { $0.screen?.id.rawValue } ?? context.display
            located.region = place.map { current.region(at: $0.point, on: $0.screen) } ?? context.region
            return located
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputSession {
    func observeContext(in session: Session) async {
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                await Observations({ session.store.profiles }).removeDuplicates().forEach { profiles in
                    self.contextSource.update(profiles)
                    self.update { current in current.profile = current.device.flatMap { profiles.profile(for: Device.ID(rawValue: $0))?.rawValue } }
                }
            }
            group.addTask { @MainActor in await Observations({ session.store.keyboard.layout }).removeDuplicates().forEach { layout in self.update { $0.keyboardType = layout } } }
            group.addTask { @MainActor in await KeyboardLayout.InputSource.changes().forEach { source in self.update { $0.source = source } } }
            group.addTask { @MainActor in
                let languages = Observations { session.store.imported?.global.language }
                await combineLatest(RuleContext.Preferences.changes(), languages).forEach { current, language in
                    var preferences = current
                    preferences.language = language ?? current.language
                    self.adopt(preferences)
                }
            }
            group.addTask { @MainActor in await self.observeFocus(in: session) }
            group.addTask { @MainActor in
                await session.windows.contactFrames().forEach { frame in
                    let counts = session.store.imported?.machine?.multitouch != false
                    let contacts = frame.contacts.map { ContactCounter.Contact(id: $0.pathID, position: $0.position, size: $0.zTotal ?? 0, isTouching: $0.state == .touching) }
                    self.receive(counts ? contacts : [], from: frame.deviceID, at: frame.timestamp, options: session.store.input.contacts)
                }
                self.clearContacts()
            }
            group.addTask { @MainActor in
                await zip(RunningApplication.changes(of: .frontmost), (0...).async).forEach { result, position in
                    switch result {
                    case .success(let application):
                        let observes = session.store.imported?.global.observesApplication != false
                        let entry = application.map { RuleContext.Application(identifier: $0.bundleIdentifier, executable: $0.executableURL?.path(percentEncoded: false)) }
                        self.update { $0.activate(observes ? entry : nil) }
                        self.trigger(.frontmost, app: position > 0 ? application?.bundleIdentifier : nil)
                    case .failure(let error): session.report(error)
                    }
                }
            }
            group.addTask { @MainActor in
                await RunningApplication.bundleChanges().forEach { opened, closed in
                    self.update { context in context.applications.removeAll { $0.identifier.map(closed.contains) == true } }
                    closed.sorted().forEach { self.trigger(.closed, app: $0) }
                    opened.sorted().forEach { self.trigger(.opened, app: $0) }
                }
            }
            group.addTask { @MainActor in
                let height = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
                await session.windows.snapshots().forEach { desktop in
                    let focus = desktop.windows.first { $0.id == desktop.focusedWindowID }
                    self.contextSource.update(desktop, titleHeight: height)
                    let observes = session.store.imported?.global.observesWindow != false
                    self.update { current in
                        (current.window, current.element.windowFrame) = observes ? (focus?.title, focus?.frame) : (nil, nil)
                        current.display = desktop.activeDisplayID?.rawValue
                    }
                }
            }
            group.addTask { @MainActor in
                let center = NotificationCenter.default
                let resets = merge(
                    center.signals(of: Date.self, for: .systemClockDidChange), center.signals(of: TimeZone.self, for: .systemTimeZoneDidChange),
                    NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didWake))
                let hours = chain(CollectionOfOne(()).async, resets).flatMapLatest { _ in
                    let calendar = Calendar.autoupdatingCurrent
                    let changes = AsyncStream<Int>(unfolding: {
                        let now = Date.now
                        switch calendar.dateInterval(of: .hour, for: now)?.end {
                        case let next?:
                            do { try await Task.sleep(for: .seconds(next.timeIntervalSince(now))) } catch { return nil }
                            return calendar.component(.hour, from: .now)
                        case nil: return nil
                        }
                    })
                    return chain(CollectionOfOne(calendar.component(.hour, from: .now)).async, changes)
                }
                await hours.removeDuplicates().forEach { hour in self.update { $0.hour = hour } }
            }
            group.addTask { @MainActor in
                do throws(HostError) {
                    let power = try SystemSleep.powerChanges(acknowledgment: .manual)
                    await power.forEach { change in
                        defer { do throws(HostError) { try change.allow() } catch { session.report(error) } }
                        switch change.message {
                        case .willSleep:
                            self.unstick()
                            self.clearContacts()
                        default: return
                        }
                    }
                } catch { session.report(error) }
            }
        }
    }

    // --- [FOCUS]

    private func observeFocus(in session: Session) async {
        let client = AccessibilityClient()
        defer { client.close() }
        let wanted = Observations { session.store.imported?.global.observesElement != false }.removeDuplicates()
        let applications = combineLatest(RunningApplication.changes(of: .frontmost), wanted).map { front, isWanted in isWanted ? front.success.flatMap(\.self) : nil }
        await applications.flatMapLatest { application in Self.focus(in: application, using: client) }.removeDuplicates().forEach { focused in
            self.update { context in (context.element.role, context.element.subrole, context.element.title) = (focused.role, focused.subrole, focused.title) }
        }
    }

    private nonisolated static func focus(in application: RunningApplication?, using client: AccessibilityClient) -> AsyncStream<RuleContext.Element> {
        let (elements, sink) = AsyncStream<RuleContext.Element>.makeStream(bufferingPolicy: .bufferingNewest(1))
        sink.yield(.init())
        let task = Task {
            defer { sink.finish() }
            do throws(AccessibilityError) {
                let root = try AccessibilityError.require(application?.process, or: .absent)
                let element = try client.application(root)
                try await element.withNotifications([.focusedUIElementChanged, .focusedWindowChanged, .titleChanged]) { changes async throws(AccessibilityError) in
                    sink.yield(await element.focused)
                    try await changes.forEach { _ in sink.yield(await element.focused) }
                }
            } catch { return }
        }
        sink.onTermination = { _ in task.cancel() }
        return elements
    }

    private func trigger(_ change: ApplicationEvent, app: String?) {
        switch app {
        case nil: return
        case let id?: router.route(PhysicalEvent(trigger: .application(change), edge: .pulse, timestamp: .inputTime), application: id)
        }
    }
}

extension Element {
    fileprivate nonisolated var focused: RuleContext.Element {
        get async {
            let field = await Result { () async throws(AccessibilityError) in try await self.focusedUIElement() }.success
            let facts = await Result { () async throws(AccessibilityError) in try await field?.observations(\.role, \.subrole, \.title) }.success.flatMap(\.self)
            return RuleContext.Element(role: facts?.0.success?.rawValue, subrole: facts?.1.success?.rawValue, title: facts?.2.success)
        }
    }
}
