internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum AccessibilitySwitch: Sendable {
    enum Kind: CaseIterable, Sendable {
        case manualAccessibility
        case enhancedUserInterface

        var key: Attribute<Bool> {
            switch self {
            case .manualAccessibility: Element.Names().manualAccessibility
            case .enhancedUserInterface: Element.Names().enhancedUserInterface
            }
        }
    }

    case available
    case refused
    case alreadyEnabled
    case enabled
    case unconfirmed

    init() { self = .available }

    var isOwed: Bool { self == .enabled || self == .unconfirmed }
    var isServed: Bool { self == .enabled || self == .alreadyEnabled }

    mutating func launched() { self = self == .refused ? .available : self }

    mutating func wrote(_ enabled: Bool, acknowledged: Result<Bool, AutomationError>, launched: Bool) {
        self =
            switch (self, enabled, acknowledged) {
            case (_, false, .success), (_, _, .failure(.system(.noSuchProcess))): .available
            case (.available, true, .success(true)): .enabled
            case (.available, true, .failure(.unansweredMayHaveRun)): .unconfirmed
            case (.available, true, .failure(let failure)) where failure.isUnanswered || failure == .cancelled: .available
            case (.available, true, _) where launched: .refused
            case (.available, _, _), (.refused, _, _), (.alreadyEnabled, _, _), (.enabled, _, _), (.unconfirmed, _, _): self
            }
    }

    mutating func read(served: Bool) -> Bool {
        let changed = served != isServed
        self =
            switch (self, served) {
            case (.enabled, true), (.unconfirmed, true): .enabled
            case (_, true): .alreadyEnabled
            case (.refused, false): .refused
            case (_, false): .available
            }
        return changed
    }

    func borrowing() -> Self { self == .available ? .alreadyEnabled : self }
}

protocol AccessibilityAssistance: Actor {
    associatedtype Timing: Clock<Duration>

    var assistanceClock: Timing { get }
    var webContentCompletes: Timing.Instant? { get set }
    var webContentDelay: Duration { get }
    var closed: Bool { get }
    var tracking: ApplicationSession.ObservationMode { get }
    var webContentProbes: [SessionPolicy.WebContentProbe] { get }
    var launched: Bool { get }
    var switches: [AccessibilitySwitch.Kind: AccessibilitySwitch] { get set }
    var assisting: EnhancedUserInterfaceSession { get }

    func webAreaReadings(_ ids: [ElementID]) async -> [Result<AXUIElement.Attributes, AccessibilityError>]
    func readAssistance(_ kinds: [AccessibilitySwitch.Kind]) async throws(AutomationError) -> [Result<Bool, AccessibilityError>]
    func readAssistance(_ kind: AccessibilitySwitch.Kind, ignoringCircuit: Bool) async throws(AccessibilityError) -> Bool
    func setAssistance(_ kind: AccessibilitySwitch.Kind, enabled: Bool, ignoringCircuit: Bool) async throws(AccessibilityError)
    func send(_ messages: ApplicationSession.Message?...)
}

extension AccessibilityAssistance {
    private var needsAssistance: Bool { !closed && tracking == .active }
    private var completesWebContent: Bool { switches[.manualAccessibility]?.isServed != true && (switches[.enhancedUserInterface] == .available || assisting.restorationPending) }

    func report(_ failure: AutomationError?) { send(failure.map(ApplicationSession.Message.failure)) }

    // --- [ENABLING]

    func enable(_ kind: AccessibilitySwitch.Kind, while isWanted: () -> Bool = { true }) async -> AutomationError? {
        do throws(AutomationError) {
            return try await assisting.withLock { () async throws(AutomationError) in
                switch (kind, switches[kind]) {
                case _ where !needsAssistance || !isWanted(): return nil
                case (.enhancedUserInterface, _) where assisting.isSuspended:
                    switches[kind] = switches[kind]?.borrowing()
                    return nil
                case (.enhancedUserInterface, _) where assisting.restorationPending: return await restore { needsAssistance && isWanted() }
                case (_, .available?): return try await enableAvailable(kind, while: isWanted)
                case (_, .refused?), (_, .alreadyEnabled?), (_, .enabled?), (_, .unconfirmed?), (_, nil): return nil
                }
            }
        } catch { return error }
    }

    private func enableAvailable(_ kind: AccessibilitySwitch.Kind, while isWanted: () -> Bool) async throws(AutomationError) -> AutomationError? {
        switch await Result(catching: { () async throws(AccessibilityError) in try await readAssistance(kind, ignoringCircuit: false) }) {
        case .success(true):
            switches[kind] = .alreadyEnabled
            return nil
        case .failure(let failure) where !failure.isAbsent || failure == .null || failure == .missing: throw AutomationError(failure)
        case .success(false), .failure: return needsAssistance && isWanted() ? await write(kind, enabled: true) : nil
        }
    }

    private func restore(while isWanted: () -> Bool) async -> AutomationError? {
        let reading = { [self] () async throws(AccessibilityError) in try await readAssistance(.enhancedUserInterface, ignoringCircuit: true) }
        let current = await Result(catching: reading)
        let written: Result<Void, AccessibilityError>? =
            switch current {
            case .success(false) where isWanted(): await Result { () async throws(AccessibilityError) in try await setAssistance(.enhancedUserInterface, enabled: true, ignoringCircuit: true) }
            case .success, .failure: nil
            }
        let enabledAt = assistanceClock.now
        let isUncertain =
            switch written {
            case .success?: true
            case .failure(let failure)?: failure == .unansweredMayHaveRun
            case nil: false
            }
        let confirmed = isUncertain ? await Result(catching: reading) : current
        switch (confirmed, written) {
        case (.success(true), _):
            assisting.relinquish()
            switches[.enhancedUserInterface] = switches[.enhancedUserInterface]?.borrowing()
            webContentCompletes = written != nil && needsAssistance ? enabledAt.advanced(by: webContentDelay) : webContentCompletes
            return nil
        case (.success(false), nil): return nil
        case (.success(false), .success?): return .readBack(.bool(false))
        case (_, .failure(let failure)?): return AutomationError(failure).adding([isUncertain ? confirmed.mapError(AutomationError.init).failure : nil])
        case (.failure(let failure), _): return AutomationError(failure)
        }
    }

    private func write(_ kind: AccessibilitySwitch.Kind, enabled: Bool) async -> AutomationError? {
        let acknowledged = await Result { () async throws(AccessibilityError) -> Bool in
            do throws(AccessibilityError) {
                try await setAssistance(kind, enabled: enabled, ignoringCircuit: !enabled)
                return true
            } catch where enabled && error.isAbsent { return false }
        }.mapError(AutomationError.init)
        let enabledAt = assistanceClock.now
        switches[kind]?.wrote(enabled, acknowledged: acknowledged, launched: launched)
        let completes = kind == .enhancedUserInterface && enabled && needsAssistance && acknowledged == .success(true)
        webContentCompletes = completes ? enabledAt.advanced(by: webContentDelay) : webContentCompletes
        return acknowledged.failure.flatMap { failure in !enabled && failure == .system(.noSuchProcess) ? nil : failure }
    }

    // --- [MONITORING]

    func completeWebContent(of elements: some Sequence<ElementSnapshot<ElementID>>) async {
        let areas = needsAssistance && completesWebContent ? elements.compactMap { $0.role == .webAreaRole ? $0.id : nil } : []
        let isIncomplete = areas.isEmpty ? false : await webAreaReadings(areas).contains { answer in answer.success.map { fields in webContentProbes.contains(where: fields.omitsContent) } == true }
        report(isIncomplete ? await enable(.enhancedUserInterface) { completesWebContent } : nil)
    }

    func webContentCompleted() async -> Bool {
        let expected = webContentCompletes
        let reached =
            switch expected {
            case let instant?: (try? await assistanceClock.sleep(until: instant, tolerance: nil)) != nil
            case nil: false
            }
        let isCompleted = reached && !closed && webContentCompletes == expected
        webContentCompletes = isCompleted ? nil : webContentCompletes
        return isCompleted
    }

    func shifted() async -> Bool {
        do throws(AutomationError) {
            return try await assisting.withLock { () async throws(AutomationError) in
                let kinds = AccessibilitySwitch.Kind.allCases.filter { kind in kind != .enhancedUserInterface || !(assisting.isSuspended || assisting.restorationPending) }
                let readings = try await readAssistance(kinds)
                return zip(kinds, readings).compactMap { kind, reading in reading.success.flatMap { served in switches[kind]?.read(served: served) } }.contains(true)
            }
        } catch {
            report(closed || Task.isCancelled ? nil : error)
            return false
        }
    }

    // --- [RELEASE]

    func relinquish() async {
        await withTaskCancellationShield {
            _ = try? await assisting.withLock {
                webContentCompletes = needsAssistance ? webContentCompletes : nil
                await AccessibilitySwitch.Kind.allCases.async.forEach(isolation: self) { kind in report(await release(kind)) }
            }
        }
    }

    private func release(_ kind: AccessibilitySwitch.Kind) async -> AutomationError? {
        switch (kind, switches[kind]) {
        case _ where needsAssistance: return nil
        case (.enhancedUserInterface, let held?) where held.isOwed:
            assisting.relinquish()
            return await write(kind, enabled: false)
        case (.enhancedUserInterface, _) where assisting.restorationPending: return await restore { true }
        case (.manualAccessibility, let held?) where held.isOwed: return await write(kind, enabled: false)
        case (_, _): return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAccessibility.Attribute { static let chromeAXNodeId = Self(rawValue: "ChromeAXNodeId") }

extension AXUIElement.Attributes {
    fileprivate func omitsContent(_ probe: SessionPolicy.WebContentProbe) -> Bool {
        let absences: Set<AttributeObservation<AXElementHandle>> = [.null, .refused(.attributeUnsupported), .refused(.noValue)]
        return self[probe.engine]?.observation.is(\.value) == true && self[probe.content].map { field in absences.contains(field.observation) } == true
    }
}
