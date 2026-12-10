public import AppKit
public import CoreGraphics
internal import PrivateSPI.SkyLightProcesses
internal import PrivateSPI.WindowOverlay

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: String, Hashable, Codable, Sendable, CaseIterable {
    case positionThenSize
    case sizeThenPosition
    case tripleSet
}

public struct FrameWritePolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    public let mode: FrameWriteMode
    public let suspendEnhancedUserInterface: Bool
    public let verifyReadBack: Bool
    public let readBackTolerance: Double
    public let focusStepDelay: Duration

    // --- [CONSTANTS]

    public static let `default` = Self()

    // --- [INITIALIZATION]

    public init(
        mode: FrameWriteMode = .tripleSet,
        suspendEnhancedUserInterface: Bool = true,
        verifyReadBack: Bool = false,
        readBackTolerance: Double = 2.0,
        focusStepDelay: Duration = .milliseconds(12),
    ) {
        self.mode = mode
        self.suspendEnhancedUserInterface = suspendEnhancedUserInterface
        self.verifyReadBack = verifyReadBack
        self.readBackTolerance = readBackTolerance
        self.focusStepDelay = focusStepDelay
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class OwnWindowRegistry {
    // --- [STATE]

    private final class WeakWindowBox {
        weak var window: NSWindow?

        init(_ window: NSWindow) {
            self.window = window
        }
    }

    private var entries: [CGWindowID: WeakWindowBox] = [:]

    public init() {}

    // --- [OPERATIONS]

    public func register(_ window: NSWindow) {
        guard window.windowNumber > 0 else { return }
        entries[CGWindowID(window.windowNumber)] = WeakWindowBox(window)
    }

    public func unregister(windowID: CGWindowID) {
        entries.removeValue(forKey: windowID)
    }

    public func contains(windowID: CGWindowID) -> Bool {
        pruneDead()
        return entries[windowID]?.window != nil
    }

    public func setFrame(_ frame: CGRect, for windowID: CGWindowID) -> Bool {
        pruneDead()
        guard let window = entries[windowID]?.window else { return false }
        window.setFrame(frame, display: true, animate: false)
        return true
    }

    public func focus(windowID: CGWindowID) -> Bool {
        pruneDead()
        guard let window = entries[windowID]?.window else { return false }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    private func pruneDead() {
        entries = entries.filter { _, box in box.window != nil }
    }
}

package enum FrameWriter {
    // --- [WITNESSES]

    package typealias SingleWindowActivator = @Sendable (CGWindowID, pid_t, Bool, ServerConnection) throws(WindowServerError) -> Void

    package static let systemAssistiveTechnologyActive: @Sendable () async -> Bool = {
        await MainActor.run {
            NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        }
    }

    package static let skyLightFocus: SingleWindowActivator = { windowID, pid, sameAppHandoff, connection throws(WindowServerError) in
        var psn: UInt64 = 0
        guard unsafe rasm_sls_pid_psn_get(pid, &psn) else {
            throw WindowServerError(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        try connection.focusProcess(pid: pid, windowID: windowID, options: 0x2)
        let keyStatus = CGError(rawValue: rasm_focus_key_window_post(psn, windowID)) ?? .failure
        guard keyStatus == .success else {
            throw WindowServerError(keyStatus, subject: "rasm_focus_key_window_post(\(windowID))")
        }
        if sameAppHandoff {
            let handoffStatus = CGError(rawValue: rasm_focus_same_app_handoff_post(psn)) ?? .failure
            guard handoffStatus == .success else {
                throw WindowServerError(handoffStatus, subject: "rasm_focus_same_app_handoff_post(\(pid))")
            }
        }
    }

    // --- [WRITES]

    package static func apply(
        _ targetFrame: CGRect,
        to windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
        policy: FrameWritePolicy = .default,
        ownWindows: OwnWindowRegistry? = nil,
        isAssistiveTechnologyActive: @escaping @Sendable () async -> Bool = systemAssistiveTechnologyActive,
    ) async throws(WindowServerError) -> CGRect {
        if let ownWindows {
            let handledLocally = await MainActor.run {
                ownWindows.setFrame(targetFrame, for: windowID)
            }
            if handledLocally {
                return targetFrame
            }
        }

        return try await withSuspendedEnhancedUserInterface(
            for: pid,
            accessor: accessor,
            shouldSuspend: policy.suspendEnhancedUserInterface,
            isAssistiveTechnologyActive: isAssistiveTechnologyActive,
        ) { () throws(WindowServerError) -> CGRect in
            try writeAttributesAndVerify(
                targetFrame,
                to: windowID,
                pid: pid,
                accessor: accessor,
                mode: policy.mode,
                verifyReadBack: policy.verifyReadBack,
                tolerance: policy.readBackTolerance,
            )
        }
    }

    package static func withSuspendedEnhancedUserInterface<ResultValue>(
        for pid: pid_t,
        accessor: AXWindowAccess,
        shouldSuspend: Bool,
        isAssistiveTechnologyActive: @Sendable () async -> Bool = systemAssistiveTechnologyActive,
        _ body: () throws(WindowServerError) -> ResultValue,
    ) async throws(WindowServerError) -> ResultValue {
        guard
            shouldSuspend,
            !(await isAssistiveTechnologyActive()),
            let wasEnhanced = try readEnhancedUserInterface(for: pid, accessor: accessor)
        else {
            return try body()
        }

        let needsRestore = wasEnhanced ? (try disableEnhancedUserInterface(for: pid, accessor: accessor)) : false
        defer {
            if needsRestore {
                _ = try? accessor.setEnhancedUserInterface(true, pid)
            }
        }
        return try body()
    }

    private static func readEnhancedUserInterface(
        for pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(WindowServerError) -> Bool? {
        do throws(WindowServerError) {
            return try accessor.enhancedUserInterface(pid)
        } catch {
            guard isToleratedEnhancedUIError(error) else { throw error }
            return nil
        }
    }

    private static func disableEnhancedUserInterface(
        for pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(WindowServerError) -> Bool {
        do throws(WindowServerError) {
            try accessor.setEnhancedUserInterface(false, pid)
            return true
        } catch {
            guard isToleratedEnhancedUIError(error) else { throw error }
            return false
        }
    }

    package static func writeAttributesAndVerify(
        _ targetFrame: CGRect,
        to windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
        mode: FrameWriteMode,
        verifyReadBack: Bool,
        tolerance: Double,
    ) throws(WindowServerError) -> CGRect {
        for attribute in writeSequence(for: mode) {
            try accessor.writeFrameAttribute(attribute, .rect(targetFrame), windowID, pid)
        }
        let resolved = try accessor.frame(windowID, pid) ?? targetFrame
        if verifyReadBack, !framesRoughlyEqual(resolved, targetFrame, tolerance: tolerance) {
            throw WindowServerError(subject: "window \(windowID) frame", reason: .readBack(.rect(resolved)))
        }
        return resolved
    }

    // --- [FOCUS]

    package static func focusWindow<ClockType: Clock>(
        windowID: CGWindowID,
        pid: pid_t,
        connection: ServerConnection,
        accessor: AXWindowAccess,
        sameAppHandoff: Bool = false,
        activateSingleWindow: SingleWindowActivator = skyLightFocus,
        ownWindows: OwnWindowRegistry? = nil,
        policy: FrameWritePolicy = .default,
        clock: ClockType = ContinuousClock(),
    ) async throws(WindowServerError) where ClockType.Duration == Duration {
        if let ownWindows {
            let focusedOwn = await MainActor.run {
                ownWindows.focus(windowID: windowID)
            }
            if focusedOwn {
                return
            }
        }

        try activateSingleWindow(windowID, pid, sameAppHandoff, connection)
        if policy.focusStepDelay > .zero {
            do {
                try await clock.sleep(for: policy.focusStepDelay)
            } catch {
                throw WindowServerError(subject: "focus window \(windowID)", reason: .cancelled)
            }
        }
        try accessor.performRaise(windowID, pid)
    }

    // --- [SYSTEM_MENU]

    package static func invokeSystemTilingMenu(
        selectorName: String,
        windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(WindowServerError) {
        try accessor.performSystemMenuAction(selectorName, windowID, pid)
    }

    // --- [HELPERS]

    package static func writeSequence(for mode: FrameWriteMode) -> [NSAccessibility.Attribute] {
        switch mode {
            case .positionThenSize: [.position, .size]
            case .sizeThenPosition: [.size, .position]
            case .tripleSet: [.size, .position, .size]
        }
    }

    private static func isToleratedEnhancedUIError(_ error: WindowServerError) -> Bool {
        switch error.reason {
            case .unanswered, .unansweredMayHaveRun, .notOpen:
                true
            case .accessibility(let status):
                status.code == .cannotComplete || status.code == .attributeUnsupported || status.code == .notImplemented
            default:
                false
        }
    }

    private static func framesRoughlyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: Double) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }
}
