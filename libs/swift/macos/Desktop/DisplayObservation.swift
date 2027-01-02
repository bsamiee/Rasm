package import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
package import Foundation
internal import Host
internal import MemberwiseInit
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.fileprivate) private final class Observer: NSObject, Sendable {
    fileprivate let changed: @Sendable () -> Void

    override func observeValue(forKeyPath _: String?, of _: Any?, change _: [NSKeyValueChangeKey: Any]?, context _: UnsafeMutableRawPointer?) { changed() }
}

private struct Preferences: ~Sendable {
    enum Manager: String, CaseIterable, Sendable {
        case enabled = "GloballyEnabled"
        case hidden = "AutoHide"
        case edges = "EnableTilingByEdgeDrag"
        case top = "EnableTopTilingByEdgeDrag"
        case optionKey = "EnableTilingOptionAccelerator"
    }

    enum Dock: String, CaseIterable, Sendable {
        case orientation
        case missionControl = "enterMissionControlByTopWindowDrag"
    }

    let windowManager: UserDefaults?
    let dock: UserDefaults?

    var keys: [(UserDefaults?, String)] { Manager.allCases.map { (windowManager, $0.rawValue) } + Dock.allCases.map { (dock, $0.rawValue) } }

    var stageManagerEdge: Direction? {
        let dockEdge = dock?.string(forKey: Dock.orientation.rawValue).flatMap(Direction.init(rawValue:))
        let leading = Locale.preferredLocales.first?.language.characterDirection == .rightToLeft ? Direction.right : .left
        let isShown = windowManager?.bool(forKey: Manager.enabled.rawValue) == true && windowManager?.bool(forKey: Manager.hidden.rawValue) == false
        return isShown ? dockEdge?.axis == .horizontal ? dockEdge?.opposite : leading : nil
    }

    func reading(separateSpaces: Bool) -> (stageManagerEdge: Direction?, systemTiling: Display.SystemTiling) {
        let tiling = Display.SystemTiling(windowManager: { key in windowManager?.object(forKey: key) as? Bool }, dock: { key in dock?.object(forKey: key) as? Bool }, separateSpaces: separateSpaces)
        return (stageManagerEdge, tiling)
    }
}

final class DisplayObservation: Sendable {
    private struct Installation: Sendable {
        enum Phase: Sendable { case starting, pending, active }

        let id = UUID()
        var attachments: [Display.ID: UUID?] = [:]
        var phase = Phase.starting
        var configuring = false
        var revision: UInt64 = 0

        var observation: Display.Observation? { phase == .active && !configuring ? .init(source: id, revision: revision) : nil }

        mutating func requestReading() -> Display.Observation? {
            phase = phase == .active ? .active : .pending
            return observation
        }

        mutating func attachment(of display: Display.ID) -> UUID? {
            let attachment = attachments[display] ?? UUID()
            attachments.updateValue(attachment, forKey: display)
            return attachment
        }
    }

    private struct Hardware: Sendable {
        private(set) var attachmentRevision: UInt64 = 0
        var installation: Installation?

        mutating func sample(of display: Display.ID) -> (attachment: UUID?, revision: UInt64)? {
            switch installation?.phase {
            case .active: return installation?.attachment(of: display).map { ($0, attachmentRevision) }
            case nil, .starting, .pending: return (nil, attachmentRevision)
            }
        }

        mutating func record(_ flags: CGDisplayChangeSummaryFlags, of display: Display.ID, from source: UUID) -> [Void] {
            switch installation?.id {
            case source where flags.contains(.beginConfigurationFlag):
                installation?.configuring = true
                return []
            case source:
                let held = installation?.attachments[display]
                let attachment: UUID?? = flags.contains(.addFlag) ? .none : flags.contains(.removeFlag) ? .some(nil) : held
                installation?.configuring = false
                installation?.revision += 1
                installation?.attachments[display] = attachment
                attachmentRevision += flags.isDisjoint(with: [.addFlag, .removeFlag]) ? 0 : 1
                return installation?.requestReading() == nil ? [] : [()]
            default: return []
            }
        }
    }

    private static let handlers = CallbackRegistry<@Sendable (Display.ID, CGDisplayChangeSummaryFlags) -> Void>()
    private static let reconfigured: CGDisplayReconfigurationCallBack = { display, flags, context in unsafe handlers[context]?(Display.ID(rawValue: display), flags) }

    static let system = DisplayObservation(windowManager: "com.apple.WindowManager", dock: "com.apple.dock") { handler throws(DesktopError) in
        let registration = handlers.register(handler)
        try unsafe CGDisplayRegisterReconfigurationCallback(reconfigured, registration.context).checked(.reconfigurationCallback)
        return {
            registration.cancel()
            _ = unsafe CGDisplayRemoveReconfigurationCallback(reconfigured, registration.context)
        }
    }

    private let domains: Mutex<Preferences>
    private let register: @Sendable (@escaping @Sendable (Display.ID, CGDisplayChangeSummaryFlags) -> Void) throws(DesktopError) -> @Sendable () -> Void
    private let hardware = Mutex(Hardware())

    private let hardwareEvents = Broadcast<Void>()
    private let settingEvents = Broadcast<Void>()
    private let settingsSource = Mutex<UUID?>(nil)

    init(windowManager: String?, dock: String?, register: @escaping @Sendable (@escaping @Sendable (Display.ID, CGDisplayChangeSummaryFlags) -> Void) throws(DesktopError) -> @Sendable () -> Void) {
        domains = Mutex(Preferences(windowManager: windowManager.flatMap(UserDefaults.init(suiteName:)), dock: dock.flatMap(UserDefaults.init(suiteName:))))
        self.register = register
    }

    // --- [HARDWARE]

    var observation: Display.Observation? { hardware.withLock { $0.installation?.requestReading() } }

    fileprivate func isCurrent(_ observation: Display.Observation) -> Bool { hardware.withLock { $0.installation?.observation == observation } }

    func hardwareChanges() throws(DesktopError) -> AsyncStream<Void> {
        try hardwareEvents.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DesktopError) -> @Sendable () -> Void in
            let installation = Installation()
            hardware.withLock { $0.installation = installation }
            do throws(DesktopError) {
                let unregister = try register { [self, source = installation.id] display, flags in
                    hardware.withLock { state in hardwareEvents.enqueue(state.record(flags, of: display, from: source)) }?()
                }
                hardware.withLock { state in
                    let missed: [Void] = state.installation?.phase == .pending ? [()] : []
                    state.installation?.phase = .active
                    return hardwareEvents.enqueue(missed)
                }?()
                return { [self] in
                    hardware.withLock { $0.installation = nil }
                    unregister()
                }
            } catch {
                hardware.withLock { $0.installation = nil }
                throw error
            }
        }
    }

    func isAttached(_ attachment: UUID, to display: Display.ID) -> Bool { hardware.withLock { state in state.installation?.attachments[display] == attachment } }

    func sampling<Value>(_ display: Display.ID, _ read: (_ attachment: UUID?) -> Value?) -> Value? {
        hardware.withLock { state in state.sample(of: display) }.flatMap { attachment, revision in
            let value = read(attachment)
            let current = attachment.map { isAttached($0, to: display) } ?? hardware.withLock { state in state.attachmentRevision == revision }
            return current ? value : nil
        }
    }

    // --- [SETTINGS]

    @MainActor var preferences: (stageManagerEdge: Direction?, systemTiling: Display.SystemTiling) {
        let separate = NSScreen.screensHaveSeparateSpaces
        return domains.withLock { $0.reading(separateSpaces: separate) }
    }

    func settingChanges() -> AsyncStream<Void> {
        settingEvents.stream(bufferingPolicy: .bufferingNewest(1)) {
            let source = UUID()
            settingsSource.withLock { $0 = source }
            let observer = Observer { [self] in settingsSource.withLock { held in held == source ? settingEvents.enqueue([()]) : nil }?() }
            domains.withLock { $0.keys.forEach { domain, key in unsafe domain?.addObserver(observer, forKeyPath: key, options: [], context: nil) } }
            let center = NotificationCenter.default
            let locale = center.addObserver(of: Locale.self, for: .currentLocaleDidChange) { _ in observer.changed() }
            let color = center.addObserver(of: NSScreen.self, for: .colorSpaceDidChange) { _ in observer.changed() }
            return { [self] in
                settingsSource.withLock { $0 = nil }
                center.removeObserver(locale)
                center.removeObserver(color)
                domains.withLock { $0.keys.forEach { domain, key in unsafe domain?.removeObserver(observer, forKeyPath: key, context: nil) } }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    public struct Observation: Equatable, Sendable {
        fileprivate let source: UUID
        fileprivate let revision: UInt64

        public var isCurrent: Bool { DisplayObservation.system.isCurrent(self) }
    }

    public static func reconfigurations() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable {
        merge(try DisplayObservation.system.hardwareChanges(), settingChanges(), NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters))
    }

    @MainActor public static func changes(bezelRadii: @escaping @MainActor @Sendable (ID) -> BezelRadii = { _ in .zero }) throws(DesktopError) -> some AsyncSequence<[Self], Never> & Sendable {
        try reconfigurations().compactReadings(
            { await observedScreens(bezelRadii: bezelRadii)?.displays }, removingDuplicates: { previous, next in previous == next && previous.allSatisfy(\.configuration.isCurrentAttachment) })
    }

    public static func settingChanges() -> AsyncStream<Void> { DisplayObservation.system.settingChanges() }

    @MainActor public static func observedScreens(bezelRadii: @MainActor (ID) -> BezelRadii = { _ in .zero }) -> (displays: [Self], observation: Observation)? {
        DisplayObservation.system.observation.flatMap { observation in
            let displays = screens(bezelRadii: bezelRadii)
            return observation.isCurrent ? (displays, observation) : nil
        }
    }
}

extension Display.SystemTiling {
    init(windowManager: (String) -> Bool?, dock: (String) -> Bool?, separateSpaces: Bool) {
        let tiles: [(tiling: Self, key: Preferences.Manager)] = separateSpaces ? [(.edges, .edges), (.top, .top), (.optionKey, .optionKey)] : []
        self = Self(tiles.filter { windowManager($0.key.rawValue) ?? true }.map(\.tiling)).union(dock(Preferences.Dock.missionControl.rawValue) ?? true ? .missionControlAtTop : [])
    }
}

extension NSColor { package static var hasExplicitControlAccent: Bool { UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleAccentColor"] != nil } }
