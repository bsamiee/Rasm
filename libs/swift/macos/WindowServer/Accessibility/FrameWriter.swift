package import Errors
public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import PrivateSPI.SkyLightProcesses
package import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: String, Hashable, Codable, Sendable, CaseIterable {
    case automatic
    case positionThenSize
    case sizeThenPosition
    case tripleSet
}

public enum SystemWindowAction: String, Hashable, Codable, CaseIterable, Sendable {
    case enterFullScreen
    case minimize
    case minimizeAll
    case close
    case zoom
    case fill
    case center
    case leftHalf
    case rightHalf
    case topHalf
    case bottomHalf
    case topLeftQuarter
    case topRightQuarter
    case bottomLeftQuarter
    case bottomRightQuarter
    case returnToPreviousSize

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
        mode: FrameWriteMode = .automatic,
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
        window.setFrame(frame.applying(Self.quartzToAppKit), display: true, animate: false)
        return true
    }

    public func frame(for windowID: CGWindowID) -> CGRect? {
        pruneDead()
        return entries[windowID]?.window?.frame.applying(Self.quartzToAppKit)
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

    private static var quartzToAppKit: CGAffineTransform {
        CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGDisplayBounds(CGMainDisplayID()).height)
    }
}

package struct FocusDriver: Sendable {
    // --- [PROPERTIES]

    package var processSerialNumber: @Sendable (pid_t) -> UInt64?
    package var postHandoff: @Sendable (UInt64) throws(DomainError<WindowServerReason>) -> Void
    package var focusKeyWindow: @Sendable (UInt64, CGWindowID, UInt32) throws(DomainError<WindowServerReason>) -> Void

    // --- [CONSTANTS]

    package static let skyLight = Self(
        processSerialNumber: { pid in
            var psn: UInt64 = 0
            return unsafe rasm_sls_pid_psn_get(pid, &psn) ? psn : nil
        },
        postHandoff: { psn throws(DomainError<WindowServerReason>) in
            let status = CGError(rawValue: rasm_sls_focus_handoff_post(psn)) ?? .failure
            guard status == .success else {
                throw DomainError<WindowServerReason>(status, subject: "rasm_sls_focus_handoff_post(\(psn))")
            }
        },
        focusKeyWindow: { psn, windowID, frontOptions throws(DomainError<WindowServerReason>) in
            let status = CGError(rawValue: rasm_sls_focus_key_window_post(psn, windowID, frontOptions)) ?? .failure
            guard status == .success else {
                throw DomainError<WindowServerReason>(status, subject: "rasm_sls_focus_key_window_post(\(windowID))")
            }
        },
    )

    // --- [INITIALIZATION]

    package init(
        processSerialNumber: @escaping @Sendable (pid_t) -> UInt64? = { _ in 1 },
        postHandoff: @escaping @Sendable (UInt64) throws(DomainError<WindowServerReason>) -> Void = { _ in },
        focusKeyWindow: @escaping @Sendable (UInt64, CGWindowID, UInt32) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in },
    ) {
        self.processSerialNumber = processSerialNumber
        self.postHandoff = postHandoff
        self.focusKeyWindow = focusKeyWindow
    }
}

package enum FrameWriter {
    // --- [EXECUTION]

    private static let turns = TurnQueue<pid_t>()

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
        workAreas: [DisplayFrame]? = nil,
        isAssistiveTechnologyActive: @escaping @Sendable () async -> Bool = systemAssistiveTechnologyActive,
    ) async throws(DomainError<WindowServerReason>) -> CGRect {
        if let ownWindows, let result = try await applyOwnWindow(targetFrame, to: windowID, registry: ownWindows, policy: policy) {
            return result
        }

        let displays = await resolveWorkAreas(workAreas, mode: policy.mode)
        return try await withSuspendedEnhancedUserInterface(
            for: pid,
            accessor: accessor,
            shouldSuspend: policy.suspendEnhancedUserInterface,
            isAssistiveTechnologyActive: isAssistiveTechnologyActive,
        ) { () throws(DomainError<WindowServerReason>) -> CGRect in
            try writeAttributesAndVerify(
                targetFrame,
                to: windowID,
                pid: pid,
                accessor: accessor,
                mode: policy.mode,
                verifyReadBack: policy.verifyReadBack,
                tolerance: policy.readBackTolerance,
                workAreas: displays,
            )
        }
    }

    package static func apply(
        _ targetFrame: CGRect,
        to windowID: CGWindowID,
        on element: AXUIElement,
        pid: pid_t,
        connectionID: Int32,
        policy: FrameWritePolicy = .default,
        workAreas: [DisplayFrame]? = nil,
        isAssistiveTechnologyActive: @escaping @Sendable () async -> Bool = systemAssistiveTechnologyActive,
    ) async throws(DomainError<WindowServerReason>) -> CGRect {
        try await apply(
            targetFrame,
            to: windowID,
            pid: pid,
            accessor: .targeted(element, windowID: windowID, pid: pid, connectionID: connectionID),
            policy: policy,
            workAreas: workAreas,
            isAssistiveTechnologyActive: isAssistiveTechnologyActive,
        )
    }

    @MainActor
    package static func applyOwnWindow(
        _ targetFrame: CGRect,
        to windowID: CGWindowID,
        registry: OwnWindowRegistry,
        policy: FrameWritePolicy,
    ) throws(DomainError<WindowServerReason>) -> CGRect? {
        guard !Task.isCancelled else { throw DomainError<WindowServerReason>(subject: "window \(windowID) frame", reason: .cancelled) }
        guard registry.setFrame(targetFrame, for: windowID) else { return nil }
        return try verify(
            registry.frame(for: windowID),
            against: targetFrame,
            windowID: windowID,
            required: policy.verifyReadBack,
            tolerance: policy.readBackTolerance,
        )
    }

    package static func resolveWorkAreas(_ workAreas: [DisplayFrame]?, mode: FrameWriteMode) async -> [DisplayFrame] {
        guard mode == .automatic else { return [] }
        if let workAreas { return workAreas }
        return await MainActor.run { Display.workAreas().map(\.displayFrame) }
    }

    @concurrent
    package static func withSuspendedEnhancedUserInterface<ResultValue: Sendable>(
        for pid: pid_t,
        accessor: AXWindowAccess,
        shouldSuspend: Bool,
        isAssistiveTechnologyActive: @Sendable () async -> Bool = systemAssistiveTechnologyActive,
        _ body: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> ResultValue,
    ) async throws(DomainError<WindowServerReason>) -> ResultValue {
        let suspend = shouldSuspend ? !(await isAssistiveTechnologyActive()) : false
        return try await turns.perform(
            for: pid,
            cancelled: DomainError<WindowServerReason>(subject: "frame write for pid \(pid)", reason: .cancelled),
        ) { () async throws(DomainError<WindowServerReason>) -> ResultValue in
            try await accessor.perform(pid: pid, priority: .high) { () throws(DomainError<WindowServerReason>) -> ResultValue in
                guard suspend, try readEnhancedUserInterface(for: pid, accessor: accessor) == true,
                    try disableEnhancedUserInterface(for: pid, accessor: accessor)
                else { return try body() }

                let outcome = Result(catching: body)
                let restored = Result { () throws(DomainError<WindowServerReason>) in
                    try withTaskCancellationShield { () throws(DomainError<WindowServerReason>) in
                        try restoreEnhancedUserInterface(for: pid, accessor: accessor)
                    }
                }
                return switch (outcome, restored) {
                    case (.success(let value), .success): value
                    case (.failure(let error), .success), (.success, .failure(let error)): throw error
                    case (.failure(let error), .failure(let restoreError)):
                        throw DomainError<WindowServerReason>(subject: "frame write for pid \(pid)", reason: .attempts([error, restoreError]))
                }
            }
        }
    }

    private static func readEnhancedUserInterface(
        for pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(DomainError<WindowServerReason>) -> Bool? {
        do throws(DomainError<WindowServerReason>) {
            return try accessor.enhancedUserInterface(pid)
        } catch {
            guard isToleratedEnhancedUIError(error) else { throw error }
            return nil
        }
    }

    private static func disableEnhancedUserInterface(
        for pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(DomainError<WindowServerReason>) -> Bool {
        do throws(DomainError<WindowServerReason>) {
            try accessor.setEnhancedUserInterface(false, pid)
            return true
        } catch {
            guard isToleratedEnhancedUIError(error) else { throw error }
            return isAmbiguousWrite(error)
        }
    }

    private static func restoreEnhancedUserInterface(for pid: pid_t, accessor: AXWindowAccess) throws(DomainError<WindowServerReason>) {
        do throws(DomainError<WindowServerReason>) {
            try accessor.setEnhancedUserInterface(true, pid)
        } catch {
            guard isAmbiguousWrite(error), try readEnhancedUserInterface(for: pid, accessor: accessor) == true else { throw error }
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
        workAreas: [DisplayFrame] = [],
    ) throws(DomainError<WindowServerReason>) -> CGRect {
        guard !Task.isCancelled else { throw DomainError<WindowServerReason>(subject: "window \(windowID) frame", reason: .cancelled) }
        let before = mode == .automatic ? try accessor.frame(windowID, pid) : nil
        let attributes = writeSequence(for: mode, from: before, to: targetFrame, in: workAreas, tolerance: tolerance)
        if attributes.isEmpty, let before { return before }
        var uncertain = false
        for attribute in attributes {
            guard !Task.isCancelled else { throw DomainError<WindowServerReason>(subject: "window \(windowID) frame", reason: .cancelled) }
            do throws(DomainError<WindowServerReason>) {
                try accessor.writeFrameAttribute(attribute, .rect(targetFrame), windowID, pid)
            } catch {
                guard isAmbiguousWrite(error) else { throw error }
                uncertain = true
            }
        }
        return try verify(
            accessor.frame(windowID, pid),
            against: targetFrame,
            windowID: windowID,
            required: verifyReadBack || uncertain,
            tolerance: tolerance,
        )
    }

    private static func verify(
        _ readBack: CGRect?,
        against targetFrame: CGRect,
        windowID: CGWindowID,
        required: Bool,
        tolerance: Double,
    ) throws(DomainError<WindowServerReason>) -> CGRect {
        switch (required, readBack) {
            case (true, nil):
                throw DomainError<WindowServerReason>(subject: "window \(windowID) frame", reason: .unanswered)
            case (true, let resolved?) where !framesRoughlyEqual(resolved, targetFrame, tolerance: tolerance):
                throw DomainError<WindowServerReason>(subject: "window \(windowID) frame", reason: .readBack(.rect(resolved)))
            case (_, let resolved?):
                resolved
            case (false, nil):
                targetFrame
        }
    }

    // --- [FOCUS]

    package static func focusWindow(
        windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
        sameAppHandoff: Bool = false,
        frontOptions: UInt32 = 0x2,
        driver: FocusDriver = .skyLight,
        ownWindows: OwnWindowRegistry? = nil,
        policy: FrameWritePolicy = .default,
        clock: any Clock<Duration> = ContinuousClock(),
    ) async throws(DomainError<WindowServerReason>) {
        guard !Task.isCancelled else { throw DomainError<WindowServerReason>(subject: "focus window \(windowID)", reason: .cancelled) }
        if let ownWindows, await MainActor.run(body: { ownWindows.focus(windowID: windowID) }) {
            return
        }

        guard let psn = driver.processSerialNumber(pid) else {
            throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        if sameAppHandoff {
            try driver.postHandoff(psn)
            if policy.focusStepDelay > .zero {
                do {
                    try await clock.sleep(for: policy.focusStepDelay)
                } catch {
                    throw DomainError<WindowServerReason>(subject: "focus window \(windowID)", reason: .cancelled)
                }
            }
        }
        guard !Task.isCancelled else { throw DomainError<WindowServerReason>(subject: "focus window \(windowID)", reason: .cancelled) }
        try await accessor.perform(pid: pid, priority: .high) { () throws(DomainError<WindowServerReason>) in
            try withTaskCancellationShield { () throws(DomainError<WindowServerReason>) in
                try driver.focusKeyWindow(psn, windowID, frontOptions)
                try accessor.performRaise(windowID, pid)
            }
        }
    }

    // --- [SYSTEM_MENU]

    package static func invokeSystemTilingMenu(
        _ action: SystemWindowAction,
        windowID: CGWindowID,
        pid: pid_t,
        accessor: AXWindowAccess,
    ) throws(DomainError<WindowServerReason>) {
        try accessor.performSystemMenuAction(action, windowID, pid)
    }

    // --- [WRITE_SEQUENCE]

    package static func writeSequence(
        for mode: FrameWriteMode,
        from current: CGRect?,
        to target: CGRect,
        in workAreas: [DisplayFrame],
        tolerance: Double,
    ) -> [NSAccessibility.Attribute] {
        switch mode {
            case .automatic: automaticSequence(from: current, to: target, in: workAreas, tolerance: tolerance)
            case .positionThenSize: [.position, .size]
            case .sizeThenPosition: [.size, .position]
            case .tripleSet: [.size, .position, .size]
        }
    }

    private static func automaticSequence(from current: CGRect?, to target: CGRect, in workAreas: [DisplayFrame], tolerance: Double) -> [NSAccessibility.Attribute] {
        guard let current else { return [.size, .position, .size] }
        let moves = current.origin != target.origin
        let resizes = current.size != target.size
        guard moves, resizes else { return [.position, .size].filter { $0 == .position ? moves : resizes } }
        guard let source = DisplayFrame.greatestOverlap(for: current, in: workAreas),
            let destination = workAreas.first(where: { area in area.bounds.contains(target) }),
            source.id == destination.id, source.usableBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(current)
        else { return [.size, .position, .size] }
        let moved = CGRect(origin: target.origin, size: current.size)
        let resized = CGRect(origin: current.origin, size: target.size)
        let moveOverflow = overflow(moved, outside: destination.usableBounds)
        let sizeOverflow = overflow(resized, outside: source.usableBounds)
        return switch (moveOverflow + tolerance < sizeOverflow, sizeOverflow + tolerance < moveOverflow) {
            case (true, _): [.position, .size]
            case (_, true): [.size, .position]
            case (false, false): [.size, .position, .size]
        }
    }

    private static func overflow(_ rect: CGRect, outside bounds: CGRect) -> CGFloat {
        max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX)
            + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
    }

    // --- [FAILURES]

    private static func isAmbiguousWrite(_ error: DomainError<WindowServerReason>) -> Bool {
        switch error.reason {
            case .unanswered, .unansweredMayHaveRun: true
            case .accessibility(let status): status.code == .cannotComplete
            default: false
        }
    }

    private static func isToleratedEnhancedUIError(_ error: DomainError<WindowServerReason>) -> Bool {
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
