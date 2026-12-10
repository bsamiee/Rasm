public import AppKit
public import CoreGraphics
internal import PrivateSPI.SkyLightProcesses

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: String, Hashable, Codable, Sendable, CaseIterable {
    case positionThenSize
    case sizeThenPosition
    case tripleSet
}

public enum SystemTilingAction: String, Hashable, Codable, CaseIterable, Sendable {
    case enterFullScreen = "Enter Full Screen"
    case minimize = "Minimize"
    case minimizeAll = "Minimize All"
    case close = "Close"
    case zoom = "Zoom"
    case fill = "Fill"
    case center = "Center"
    case leftHalf = "Left"
    case rightHalf = "Right"
    case topHalf = "Top"
    case bottomHalf = "Bottom"
    case topLeftQuarter = "Top Left"
    case topRightQuarter = "Top Right"
    case bottomLeftQuarter = "Bottom Left"
    case bottomRightQuarter = "Bottom Right"
    case returnToPreviousSize = "Return to Previous Size"

    public var selectorIdentifier: String {
        switch self {
            case .enterFullScreen: "toggleFullScreen:"
            case .minimize: "performMiniaturize:"
            case .minimizeAll: "miniaturizeAll:"
            case .close: "performClose:"
            case .zoom: "performZoom:"
            case .fill: "_zoomFill:"
            case .center: "_zoomCenter:"
            case .leftHalf: "_zoomLeft:"
            case .rightHalf: "_zoomRight:"
            case .topHalf: "_zoomTop:"
            case .bottomHalf: "_zoomBottom:"
            case .topLeftQuarter: "_zoomTopLeft:"
            case .topRightQuarter: "_zoomTopRight:"
            case .bottomLeftQuarter: "_zoomBottomLeft:"
            case .bottomRightQuarter: "_zoomBottomRight:"
            case .returnToPreviousSize: "_zoomUndo:"
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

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

package struct FocusDriver: Sendable {
    // --- [PROPERTIES]

    package var processSerialNumber: @Sendable (pid_t) -> UInt64?
    package var postHandoff: @Sendable (UInt64) throws(WindowServerError) -> Void
    package var focusKeyWindow: @Sendable (UInt64, CGWindowID, UInt32) throws(WindowServerError) -> Void

    // --- [CONSTANTS]

    package static let skyLight = Self(
        processSerialNumber: { pid in
            var psn: UInt64 = 0
            return unsafe rasm_sls_pid_psn_get(pid, &psn) ? psn : nil
        },
        postHandoff: { psn throws(WindowServerError) in
            let status = CGError(rawValue: rasm_sls_focus_handoff_post(psn)) ?? .failure
            guard status == .success else {
                throw WindowServerError(status, subject: "rasm_sls_focus_handoff_post(\(psn))")
            }
        },
        focusKeyWindow: { psn, windowID, frontOptions throws(WindowServerError) in
            let status = CGError(rawValue: rasm_sls_focus_key_window_post(psn, windowID, frontOptions)) ?? .failure
            guard status == .success else {
                throw WindowServerError(status, subject: "rasm_sls_focus_key_window_post(\(windowID))")
            }
        },
    )

    // --- [INITIALIZATION]

    package init(
        processSerialNumber: @escaping @Sendable (pid_t) -> UInt64? = { _ in 1 },
        postHandoff: @escaping @Sendable (UInt64) throws(WindowServerError) -> Void = { _ in },
        focusKeyWindow: @escaping @Sendable (UInt64, CGWindowID, UInt32) throws(WindowServerError) -> Void = { _, _, _ in },
    ) {
        self.processSerialNumber = processSerialNumber
        self.postHandoff = postHandoff
        self.focusKeyWindow = focusKeyWindow
    }
}

package enum FrameWriter {
    // --- [WITNESSES]

    package static let systemAssistiveTechnologyActive: @Sendable () async -> Bool = {
        await MainActor.run {
            NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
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
        if let ownWindows, await MainActor.run(body: { ownWindows.setFrame(targetFrame, for: windowID) }) {
            return targetFrame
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

        let needsRestore = wasEnhanced ? try disableEnhancedUserInterface(for: pid, accessor: accessor) : false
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
        let readBack = try accessor.frame(windowID, pid)
        return switch (verifyReadBack, readBack) {
            case (true, nil):
                throw WindowServerError(subject: "window \(windowID) frame", reason: .unanswered)
            case (true, let resolved?) where !framesRoughlyEqual(resolved, targetFrame, tolerance: tolerance):
                throw WindowServerError(subject: "window \(windowID) frame", reason: .readBack(.rect(resolved)))
            case (_, let resolved?):
                resolved
            case (false, nil):
                targetFrame
        }
    }

    // --- [FOCUS]

    package static func focusWindow<ClockType: Clock>(
        windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
        sameAppHandoff: Bool = false,
        frontOptions: UInt32 = 0x2,
        driver: FocusDriver = .skyLight,
        ownWindows: OwnWindowRegistry? = nil,
        policy: FrameWritePolicy = .default,
        clock: ClockType = ContinuousClock(),
    ) async throws(WindowServerError) where ClockType.Duration == Duration {
        if let ownWindows, await MainActor.run(body: { ownWindows.focus(windowID: windowID) }) {
            return
        }

        guard let psn = driver.processSerialNumber(pid) else {
            throw WindowServerError(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        if sameAppHandoff {
            try driver.postHandoff(psn)
            if policy.focusStepDelay > .zero {
                do {
                    try await clock.sleep(for: policy.focusStepDelay)
                } catch {
                    throw WindowServerError(subject: "focus window \(windowID)", reason: .cancelled)
                }
            }
        }
        try driver.focusKeyWindow(psn, windowID, frontOptions)
        try accessor.performRaise(windowID, pid)
    }

    // --- [SYSTEM_MENU]

    package static func invokeSystemTilingMenu(
        _ action: SystemTilingAction,
        windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(WindowServerError) {
        try accessor.performSystemMenuAction(action.rawValue, windowID, pid)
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
