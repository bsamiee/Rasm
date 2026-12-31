internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
package import Foundation
internal import Host
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

final class DisplayObservation: Sendable {
    private struct Installation: Sendable {
        let id = UUID()
        var attachments: [Display.ID: UUID?] = [:]
        var pending: [Void]? = []
    }

    private struct Hardware: Sendable {
        private(set) var revision: UInt64 = 0
        var installation: Installation?

        var observation: Display.Observation? { installation.flatMap { held in held.pending == nil ? Display.Observation(source: held.id, revision: revision) : nil } }

        mutating func sample(of display: Display.ID) -> (attachment: UUID?, revision: UInt64)? {
            switch installation {
            case nil: return (nil, revision)
            case let held? where held.pending == nil:
                switch held.attachments[display] {
                case let attachment?: return attachment.map { ($0, revision) }
                case nil:
                    let attachment = UUID()
                    installation?.attachments[display] = attachment
                    return (attachment, revision)
                }
            case .some:
                installation?.pending = [()]
                return nil
            }
        }

        mutating func record(_ flags: CGDisplayChangeSummaryFlags, of display: Display.ID, from source: UUID) -> [Void] {
            switch installation {
            case let held? where held.id == source && !flags.contains(.beginConfigurationFlag):
                revision += flags.isDisjoint(with: [.addFlag, .removeFlag]) ? 0 : 1
                installation?.attachments[display] = flags.contains(.addFlag) ? nil : flags.contains(.removeFlag) ? .some(nil) : held.attachments[display]
                installation?.pending = held.pending.map { _ in [()] }
                return held.pending == nil ? [()] : []
            case .some, nil: return []
            }
        }
    }

    private static let handlers = CallbackRegistry<@Sendable (Display.ID, CGDisplayChangeSummaryFlags) -> Void>()
    private static let reconfigured: CGDisplayReconfigurationCallBack = { display, flags, context in unsafe handlers[context]?(Display.ID(rawValue: display), flags) }

    static let system = DisplayObservation(windowManager: "com.apple.WindowManager", dock: "com.apple.dock") { handler throws(DesktopError) in
        let registration = handlers.register(handler)
        try unsafe CGDisplayRegisterReconfigurationCallback(reconfigured, registration.context).checked(.reconfigurationCallback) {}
        return {
            registration.cancel()
            _ = unsafe CGDisplayRemoveReconfigurationCallback(reconfigured, registration.context)
        }
    }

    private let suites: (windowManager: String?, dock: String?)
    private let register: @Sendable (@escaping @Sendable (Display.ID, CGDisplayChangeSummaryFlags) -> Void) throws(DesktopError) -> @Sendable () -> Void
    private let hardware = Mutex(Hardware())
    private let hardwareEvents = Broadcast<Void>()
    private let settingEvents = Broadcast<Void>()
    private let settingsSource = Mutex<(id: UUID, windowManager: UserDefaults?, dock: UserDefaults?)?>(nil)

    init(windowManager: String?, dock: String?, register: @escaping @Sendable (@escaping @Sendable (Display.ID, CGDisplayChangeSummaryFlags) -> Void) throws(DesktopError) -> @Sendable () -> Void) {
        suites = (windowManager, dock)
        self.register = register
    }

    // --- [HARDWARE]

    var observation: Display.Observation? {
        hardware.withLock { state in
            state.installation?.pending = state.installation?.pending.map { _ in [()] }
            return state.observation
        }
    }

    fileprivate func isCurrent(_ observation: Display.Observation) -> Bool { hardware.withLock { $0.observation == observation } }

    func hardwareChanges() throws(DesktopError) -> AsyncStream<Void> {
        try hardwareEvents.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DesktopError) in
            let installation = Installation()
            hardware.withLock { state in state.installation = installation }
            let retire: @Sendable () -> Void = { [self] in hardware.withLock { state in state.installation = nil } }
            do throws(DesktopError) {
                let unregister = try register { [self] display, flags in hardware.withLock { state in hardwareEvents.enqueue(state.record(flags, of: display, from: installation.id)) }?() }
                hardware.withLock { state in hardwareEvents.enqueue(state.installation?.pending.take() ?? []) }?()
                return {
                    retire()
                    unregister()
                }
            } catch {
                retire()
                throw error
            }
        }
    }

    func isAttached(_ attachment: UUID, to display: Display.ID) -> Bool { hardware.withLock { state in state.installation?.attachments[display] == attachment } }

    func sampling<Value>(_ display: Display.ID, _ read: (_ attachment: UUID?) -> Value?) -> Value? {
        hardware.withLock { state in state.sample(of: display) }.flatMap { attachment, revision in
            let value = read(attachment)
            let current = attachment.map { isAttached($0, to: display) } ?? hardware.withLock { state in state.revision == revision }
            return current ? value : nil
        }
    }

    // --- [SETTINGS]

    private var defaults: (windowManager: UserDefaults?, dock: UserDefaults?) { (suites.windowManager.flatMap(UserDefaults.init(suiteName:)), suites.dock.flatMap(UserDefaults.init(suiteName:))) }

    @MainActor private lazy var domains = defaults

    @MainActor var preferences: (stageManagerEdge: Direction?, systemTiling: Display.SystemTiling) {
        (domains.windowManager?.stageManagerEdge(besideDock: domains.dock), .init(windowManager: domains.windowManager, dock: domains.dock, separateSpaces: NSScreen.screensHaveSeparateSpaces))
    }

    func settingChanges() -> AsyncStream<Void> {
        settingEvents.stream(bufferingPolicy: .bufferingNewest(1)) {
            let source = UUID()
            settingsSource.withLock { $0 = (source, nil, nil) }
            func observing<Value>(_ domain: UserDefaults?, _ key: KeyPath<UserDefaults, Value>) -> NSKeyValueObservation? {
                domain?.observe(key) { [self] _, _ in settingsSource.withLock { held in held?.id == source ? settingEvents.enqueue([()]) : nil }?() }
            }
            let domains = defaults
            let observations =
                [\UserDefaults.stageManagerIsOn, \.stageManagerHidesStrip, \.tilesAtEdges, \.tilesAtTop, \.tilesWithOptionKey].map { key in observing(domains.windowManager, key) } + [
                    observing(domains.dock, \.opensMissionControlAtTop), observing(domains.dock, \.dockOrientation)
                ]
            settingsSource.withLock { $0 = (source, domains.windowManager, domains.dock) }
            return { [self] in
                let retained = settingsSource.withLock { $0.take() }
                observations.forEach { observation in observation?.invalidate() }
                extendLifetime(retained)
            }
        }
    }
}

extension Display {
    package struct Observation: Equatable, Sendable {
        let source: UUID
        let revision: UInt64

        package var isCurrent: Bool { DisplayObservation.system.isCurrent(self) }
    }

    public static func reconfigurations() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable { merge(try DisplayObservation.system.hardwareChanges(), settingChanges()) }

    @MainActor public static func changes(bezelRadii: @escaping @MainActor @Sendable (ID) -> BezelRadii = { _ in .zero }) throws(DesktopError) -> some AsyncSequence<[Self], Never> & Sendable {
        merge(try reconfigurations(), NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)).compactReadings(
            { await observedScreens(bezelRadii: bezelRadii)?.displays }, removingDuplicates: { previous, next in previous == next && previous.allSatisfy(\.configuration.isCurrentAttachment) })
    }

    package static func settingChanges() -> AsyncStream<Void> { DisplayObservation.system.settingChanges() }

    @MainActor package static func observedScreens(bezelRadii: @MainActor (ID) -> BezelRadii = { _ in .zero }) -> (displays: [Self], observation: Observation)? {
        DisplayObservation.system.observation.flatMap { observation in
            let displays = screens(bezelRadii: bezelRadii)
            return observation.isCurrent ? (displays, observation) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display.SystemTiling {
    package init(windowManager: UserDefaults?, dock: UserDefaults?, separateSpaces: Bool) {
        let answers: [(option: Self, isOn: Bool?)] = [
            (.edges, windowManager?.tilesAtEdges), (.top, windowManager?.tilesAtTop), (.optionKey, windowManager?.tilesWithOptionKey), (.missionControlAtTop, dock?.opensMissionControlAtTop)
        ]
        let active = Self(answers.compactMap { answer in answer.isOn == false ? nil : answer.option })
        self = separateSpaces ? active : active.intersection(.missionControlAtTop)
    }
}

extension UserDefaults {
    @objc(GloballyEnabled) fileprivate dynamic var stageManagerIsOn: Bool { bool(forKey: #keyPath(UserDefaults.stageManagerIsOn)) }
    @objc(AutoHide) fileprivate dynamic var stageManagerHidesStrip: Bool { bool(forKey: #keyPath(UserDefaults.stageManagerHidesStrip)) }
    @objc(EnableTilingByEdgeDrag) fileprivate dynamic var tilesAtEdges: Bool { object(forKey: #keyPath(UserDefaults.tilesAtEdges)) as? Bool ?? true }
    @objc(EnableTopTilingByEdgeDrag) fileprivate dynamic var tilesAtTop: Bool { object(forKey: #keyPath(UserDefaults.tilesAtTop)) as? Bool ?? true }
    @objc(EnableTilingOptionAccelerator) fileprivate dynamic var tilesWithOptionKey: Bool { object(forKey: #keyPath(UserDefaults.tilesWithOptionKey)) as? Bool ?? true }
    @objc(enterMissionControlByTopWindowDrag) fileprivate dynamic var opensMissionControlAtTop: Bool { object(forKey: #keyPath(UserDefaults.opensMissionControlAtTop)) as? Bool ?? true }
    @objc(orientation) fileprivate dynamic var dockOrientation: String? { string(forKey: #keyPath(UserDefaults.dockOrientation)) }

    fileprivate func stageManagerEdge(besideDock dock: UserDefaults?) -> Direction? {
        switch (stageManagerIsOn && !stageManagerHidesStrip, dock?.dockOrientation.flatMap(Direction.init(rawValue:))) {
        case (false, _): nil
        case (true, let edge?) where edge.axis == .horizontal: edge.opposite
        case (true, _): Locale.preferredLocales.first?.language.characterDirection == .rightToLeft ? .right : .left
        }
    }
}
