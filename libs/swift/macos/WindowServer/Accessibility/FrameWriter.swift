internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
package import CasePaths
internal import Concurrency
package import CoreGraphics
package import Desktop
package import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package enum FrameWriteMode: Sendable {
    case automatic
    case positionThenSize
    case sizeThenPosition
    case tripleSet

    func attributes(from current: CGRect?, to target: CGRect, in workAreas: [DisplayFrame], tolerance: CGFloat) -> [NSAccessibility.Attribute] {
        let excess = { (rect: CGRect, bounds: CGRect) -> CGFloat in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        let balance: CGFloat? = current.flatMap { (current: CGRect) -> CGFloat? in
            DisplayFrame.greatestOverlap(for: current, in: workAreas).flatMap { (area: DisplayFrame) -> CGFloat? in
                area.bounds.contains(target) && area.usableBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(current)
                    ? excess(CGRect(origin: target.origin, size: current.size), area.usableBounds) - excess(CGRect(origin: current.origin, size: target.size), area.usableBounds) : nil
            }
        }
        return switch (self, current, balance) {
        case (.positionThenSize, _, _): [.position, .size]
        case (.sizeThenPosition, _, _): [.size, .position]
        case (.automatic, let current?, _) where current.origin == target.origin || current.size == target.size:
            (current.origin == target.origin ? [] : [.position]) + (current.size == target.size ? [] : [.size])
        case (.automatic, _, let balance?) where balance < -tolerance: [.position, .size]
        case (.automatic, _, let balance?) where balance > tolerance: [.size, .position]
        case (.automatic, _, _), (.tripleSet, _, _): [.size, .position, .size]
        }
    }
}

package enum WriteLane: Comparable, Sendable {
    case ordinary
    case park
    case closing
}

package enum SystemWindowAction: String, Sendable {
    case enterFullScreen = "toggleFullScreen:"
    case minimize = "performMiniaturize:"
    case minimizeAll = "miniaturizeAll:"
    case close = "performClose:"
    case zoom = "performZoom:"
    case fill = "_zoomFill:"
    case center = "_zoomCenter:"
    case leftHalf = "_zoomLeft:"
    case rightHalf = "_zoomRight:"
    case topHalf = "_zoomTop:"
    case bottomHalf = "_zoomBottom:"
    case topLeftQuarter = "_zoomTopLeft:"
    case topRightQuarter = "_zoomTopRight:"
    case bottomLeftQuarter = "_zoomBottomLeft:"
    case bottomRightQuarter = "_zoomBottomRight:"
    case returnToPreviousSize = "_zoomUndo:"
}

@CasePathable @dynamicMemberLookup package enum FrameWriteOutcome: Equatable, Sendable {
    case applied(CGRect)
    case skippedStale
    case failure(DomainError<WindowServerReason>)
}

// --- [MODELS] --------------------------------------------------------------------------

package struct FrameWriteRequest: Hashable, Sendable {
    package let windowID: CGWindowID
    package let pid: pid_t
    package let targetFrame: CGRect
    package let lane: WriteLane
    package let mode: FrameWriteMode?
    package let placement: WindowPlacement?

    package init(windowID: CGWindowID, pid: pid_t, targetFrame: CGRect, lane: WriteLane = .ordinary, mode: FrameWriteMode? = nil, placement: WindowPlacement? = nil) {
        (self.windowID, self.pid, self.targetFrame, self.lane, self.mode, self.placement) = (windowID, pid, targetFrame, lane, mode, placement)
    }
}

package struct FrameWritePolicy: Equatable, Sendable {
    package let mode: FrameWriteMode
    package let suspendEnhancedUserInterface: Bool
    package let verifyReadBack: Bool
    package let readBackTolerance: CGFloat

    package init(mode: FrameWriteMode = .automatic, suspendEnhancedUserInterface: Bool = true, verifyReadBack: Bool = false, readBackTolerance: CGFloat = 2) {
        (self.mode, self.suspendEnhancedUserInterface, self.verifyReadBack, self.readBackTolerance) = (mode, suspendEnhancedUserInterface, verifyReadBack, readBackTolerance)
    }
}

package struct FocusDriver: Sendable {
    package let serial: @Sendable (pid_t) -> ProcessSerial?
    package let postHandoff: @Sendable (ProcessSerial) throws(DomainError<WindowServerReason>) -> Void
    package let focusKeyWindow: @Sendable (ProcessSerial, CGWindowID, UInt32) throws(DomainError<WindowServerReason>) -> Void

    package static let skyLight = Self(
        serial: ProcessSerial.of, postHandoff: { serial throws(DomainError<WindowServerReason>) in try serial.postFocusHandoff() },
        focusKeyWindow: { serial, windowID, options throws(DomainError<WindowServerReason>) in try serial.focusKeyWindow(windowID, options: options) })
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class FrameWriter: Sendable {
    // --- [STATE]

    private struct Pending: Sendable {
        let generation = UUID()
        let request: FrameWriteRequest
    }

    private static let turns = TurnQueue<pid_t>()
    private static let unanswered: [WindowServerReason] = [.unanswered, .unansweredMayHaveRun, .accessibility(AccessibilityStatus(.cannotComplete))]
    private static let unsupported: [WindowServerReason] = [.notOpen, .accessibility(AccessibilityStatus(.attributeUnsupported)), .accessibility(AccessibilityStatus(.notImplemented))]

    private let ledger = Mutex<(pending: [CGWindowID: Pending], writing: [CGWindowID: UUID])>(([:], [:]))
    private let accessor: AXWindowAccess
    private let policy: FrameWritePolicy
    private let isAssistiveTechnologyActive: @Sendable () async -> Bool

    package init(
        accessor: AXWindowAccess, policy: FrameWritePolicy = FrameWritePolicy(),
        isAssistiveTechnologyActive: @escaping @Sendable () async -> Bool = { await MainActor.run { NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled } }
    ) { (self.accessor, self.policy, self.isAssistiveTechnologyActive) = (accessor, policy, isAssistiveTechnologyActive) }

    // --- [BATCH]

    package var pendingCount: Int { ledger.withLock { state in state.pending.count } }

    package func enqueue(_ requests: Span<FrameWriteRequest>) {
        ledger.withLock { state in
            requests.indices.forEach { index in
                let request = requests[index]
                state.pending[request.windowID] = Pending(request: request)
                state.writing[request.windowID] = nil
            }
        }
    }

    package func invalidate(windowID: CGWindowID) {
        ledger.withLock { state in
            state.pending[windowID] = nil
            state.writing[windowID] = nil
        }
    }

    package func flush() async -> [CGWindowID: FrameWriteOutcome] {
        let drained = ledger.withLock { state in
            let taken = exchange(&state.pending, with: [:])
            state.writing.merge(taken.mapValues(\.generation)) { _, latest in latest }
            return taken
        }
        let settled = await outcomes(of: drained.values, workAreas: nil) { [self] pending in ledger.withLock { state in state.writing[pending.request.windowID] == pending.generation } }
        ledger.withLock { state in state.writing = state.writing.filter { windowID, generation in drained[windowID]?.generation != generation } }
        return settled
    }

    // --- [WRITES]

    package func apply(_ target: CGRect, to windowID: CGWindowID, pid: pid_t, workAreas: [DisplayFrame]? = nil) async throws(DomainError<WindowServerReason>) -> CGRect {
        let pending = Pending(request: FrameWriteRequest(windowID: windowID, pid: pid, targetFrame: target))
        return switch await outcomes(of: [pending], workAreas: workAreas, held: { _ in true })[windowID] {
        case .applied(let frame): frame
        case .failure(let error): throw error
        case .skippedStale, nil: throw .init(subject: "window \(windowID) frame", reason: .cancelled)
        }
    }

    package func write(
        _ target: CGRect, to windowID: CGWindowID, pid: pid_t, mode: FrameWriteMode? = nil, workAreas: [DisplayFrame] = [], placement: WindowPlacement? = nil
    ) throws(DomainError<WindowServerReason>) -> CGRect {
        let resolved = mode ?? policy.mode
        let before: CGRect? = resolved == .automatic ? try accessor.frame(windowID, pid) : nil
        let attributes = resolved.attributes(from: before, to: target, in: workAreas, tolerance: policy.readBackTolerance)
        let write = { (attribute: NSAccessibility.Attribute, frame: CGRect) throws(DomainError<WindowServerReason>) -> Bool in
            try DomainError<WindowServerReason>.catching(subject: "window \(windowID) frame") { try Task.checkCancellation() }
            return switch Result(catching: { () throws(DomainError<WindowServerReason>) in try self.accessor.writeFrameAttribute(attribute, .rect(frame), windowID, pid) }) {
            case .success: false
            case .failure(Self.unanswered): true
            case .failure(let error): throw error
            }
        }
        let uncertain = try attributes.map { attribute throws(DomainError<WindowServerReason>) in try write(attribute, target) }.contains(true)
        let observed = try attributes.isEmpty ? before : accessor.frame(windowID, pid)
        return try settle(observed, against: target, placement: placement, windowID: windowID, verifying: policy.verifyReadBack || uncertain) { frame throws(DomainError<WindowServerReason>) in
            let refused = try write(.position, frame)
            return (try accessor.frame(windowID, pid), refused)
        }
    }

    private func outcomes(of requests: some Sequence<Pending>, workAreas: [DisplayFrame]?, held: @escaping @Sendable (Pending) -> Bool) async -> [CGWindowID: FrameWriteOutcome] {
        let ordered = requests.sorted { lhs, rhs in (rhs.request.lane, lhs.request.windowID) < (lhs.request.lane, rhs.request.windowID) }
        let own = await ordered.filter { pending in pending.request.pid == getpid() }.async.reduce(into: [CGWindowID: FrameWriteOutcome]()) { claimed, pending in
            let settled = await MainActor.run {
                settle([pending], held: held) { request throws(DomainError<WindowServerReason>) -> CGRect? in
                    try DomainError<WindowServerReason>.catching(subject: "window \(request.windowID) frame") { try Task.checkCancellation() }
                    return try Self.localWindow(request.windowID).map { window throws(DomainError<WindowServerReason>) -> CGRect in
                        let coordinates = CGAffineTransform.quartzToAppKit
                        window.setFrame(request.targetFrame.applying(coordinates), display: true, animate: false)
                        return try settle(window.frame.applying(coordinates), against: request.targetFrame, placement: request.placement, windowID: request.windowID, verifying: policy.verifyReadBack)
                        { frame in
                            window.setFrameOrigin(frame.applying(coordinates).origin)
                            return (window.frame.applying(coordinates), false)
                        }
                    }
                }
            }
            claimed.merge(settled) { _, latest in latest }
        }
        let claimed = own.merging(settle(ordered, held: held) { _ in nil }) { own, _ in own }
        let areas: [DisplayFrame] =
            switch workAreas {
            case let given?: given
            case nil: await Display.workAreas().map(\.displayFrame)
            }
        return await withTaskGroup(of: [CGWindowID: FrameWriteOutcome].self) { group in
            Dictionary(grouping: ordered.filter { pending in claimed[pending.request.windowID] == nil }, by: \.request.pid).forEach { pid, batch in
                group.addTask { [self] in await write(batch, of: pid, in: areas, held: held) }
            }
            return await group.reduce(into: claimed) { all, settled in all.merge(settled) { _, latest in latest } }
        }
    }

    private func write(_ batch: [Pending], of pid: pid_t, in workAreas: [DisplayFrame], held: @escaping @Sendable (Pending) -> Bool) async -> [CGWindowID: FrameWriteOutcome] {
        let suspending = policy.suspendEnhancedUserInterface ? !(await isAssistiveTechnologyActive()) : false
        let written = await Result { () async throws(DomainError<WindowServerReason>) -> [CGWindowID: FrameWriteOutcome] in
            try await Self.turns.perform(for: pid, cancelled: DomainError<WindowServerReason>(subject: "frame write for pid \(pid)", reason: .cancelled)) {
                [self] () async throws(DomainError<WindowServerReason>) -> [CGWindowID: FrameWriteOutcome] in
                try await accessor.perform(pid: pid, priority: .high) { [self] () throws(DomainError<WindowServerReason>) -> [CGWindowID: FrameWriteOutcome] in
                    let body = { [self] () throws(DomainError<WindowServerReason>) -> [CGWindowID: FrameWriteOutcome] in
                        settle(batch, held: held) { request throws(DomainError<WindowServerReason>) in
                            try write(request.targetFrame, to: request.windowID, pid: pid, mode: request.mode, workAreas: workAreas, placement: request.placement)
                        }
                    }
                    let restore = { [self] () throws(DomainError<WindowServerReason>) in
                        try withTaskCancellationShield { () throws(DomainError<WindowServerReason>) in
                            let restored: Result<Void, DomainError<WindowServerReason>> =
                                switch Result(catching: { () throws(DomainError<WindowServerReason>) in try accessor.setEnhancedUserInterface(true, pid) }) {
                                case .failure(Self.unanswered) where try enhancedUserInterface(of: pid): .success(())
                                case let restored: restored
                                }
                            try restored.get()
                        }
                    }
                    let enabled = try suspending ? enhancedUserInterface(of: pid) : false
                    let disabled: Result<Void, DomainError<WindowServerReason>>? =
                        enabled ? Result { () throws(DomainError<WindowServerReason>) in try accessor.setEnhancedUserInterface(false, pid) } : nil
                    return switch disabled {
                    case .success, .failure(Self.unanswered):
                        try AggregateError<DomainError<WindowServerReason>>.withCleanup(body, cleanup: restore) { failure, restoring in
                            DomainError<WindowServerReason>(subject: "frame write for pid \(pid)", reason: .attempts([failure, restoring]))
                        }
                    case .failure(Self.unsupported), nil: try body()
                    case .failure(let error): throw error
                    }
                }
            }
        }
        return switch written {
        case .success(let settled): settled
        case .failure(let error): settle(batch, held: held) { _ throws(DomainError<WindowServerReason>) in throw error }
        }
    }

    private func settle(_ requests: [Pending], held: (Pending) -> Bool, by write: (FrameWriteRequest) throws(DomainError<WindowServerReason>) -> CGRect?) -> [CGWindowID: FrameWriteOutcome] {
        Dictionary(
            uniqueKeysWithValues: requests.compactMap { pending -> (CGWindowID, FrameWriteOutcome)? in
                let request = pending.request
                let written: Result<CGRect?, DomainError<WindowServerReason>>? = held(pending) ? Result(catching: { () throws(DomainError<WindowServerReason>) in try write(request) }) : nil
                let outcome: FrameWriteOutcome? =
                    switch written {
                    case nil: .skippedStale
                    case .success(let frame): frame.map(FrameWriteOutcome.applied)
                    case .failure(let error): .failure(error)
                    }
                return outcome.map { outcome in (request.windowID, outcome) }
            })
    }

    private func enhancedUserInterface(of pid: pid_t) throws(DomainError<WindowServerReason>) -> Bool {
        switch Result(catching: { () throws(DomainError<WindowServerReason>) in try accessor.enhancedUserInterface(pid) }) {
        case .success(let enabled): enabled
        case .failure(Self.unanswered), .failure(Self.unsupported): false
        case .failure(let error): throw error
        }
    }

    private func settle(
        _ observed: CGRect?, against target: CGRect, placement: WindowPlacement?, windowID: CGWindowID, verifying: Bool,
        move: (CGRect) throws(DomainError<WindowServerReason>) -> (observed: CGRect?, uncertain: Bool)
    ) throws(DomainError<WindowServerReason>) -> CGRect {
        let differs = { (lhs: CGPoint, rhs: CGPoint) in abs(lhs.x - rhs.x) > self.policy.readBackTolerance || abs(lhs.y - rhs.y) > self.policy.readBackTolerance }
        switch (observed, placement) {
        case (nil, nil) where !verifying: return target
        case (nil, _): throw .init(subject: "window \(windowID) frame", reason: .unanswered)
        case (let frame?, nil) where verifying && (differs(frame.origin, target.origin) || differs(CGPoint(x: frame.width, y: frame.height), CGPoint(x: target.width, y: target.height))):
            throw .init(subject: "window \(windowID) frame", reason: .readBack(.rect(frame)))
        case (let frame?, nil): return frame
        case (let frame?, let placement?):
            switch placement.frame(accepting: frame.size) {
            case let aligned? where differs(frame.origin, aligned.origin):
                let repaired = try move(CGRect(origin: aligned.origin, size: frame.size))
                return switch repaired.observed {
                case let observed? where (verifying || repaired.uncertain) && differs(observed.origin, aligned.origin):
                    throw .init(subject: "window \(windowID) position", reason: .readBack(.rect(observed)))
                case let observed?: observed
                case nil: throw .init(subject: "window \(windowID) position", reason: .unanswered)
                }
            case .some: return frame
            case nil: throw .init(subject: "window \(windowID) frame", reason: .readBack(.rect(frame)))
            }
        }
    }

    // --- [FOCUS]

    @MainActor private static func localWindow(_ id: CGWindowID) -> NSWindow? { NSApp?.window(withWindowNumber: Int(id)) }

    package func focus(
        windowID: CGWindowID, pid: pid_t, handoff: Duration? = nil, frontOptions: UInt32 = 0x2, driver: FocusDriver = .skyLight, clock: any Clock<Duration> = ContinuousClock()
    ) async throws(DomainError<WindowServerReason>) {
        let focused = try await DomainError<WindowServerReason>.catching(subject: "focus window \(windowID)") {
            try Task.checkCancellation()
            return pid == getpid()
                ? try await MainActor.run {
                    try Task.checkCancellation()
                    return Self.localWindow(windowID).map { window in
                        window.makeKeyAndOrderFront(nil)
                        return true
                    } ?? false
                } : false
        }
        switch focused {
        case true: break
        case false:
            let serial: ProcessSerial =
                switch driver.serial(pid) {
                case let serial?: serial
                case nil: throw .init(subject: "pid \(pid)", reason: .noSuchProcess)
                }
            try await DomainError<WindowServerReason>.catching(subject: "focus window \(windowID)") {
                try Task.checkCancellation()
                try await [handoff].async.compacted().forEach { settle in
                    try driver.postHandoff(serial)
                    try await clock.sleep(for: settle)
                }
                try Task.checkCancellation()
            }
            try await accessor.perform(pid: pid, priority: .high) { [accessor] () throws(DomainError<WindowServerReason>) in
                try withTaskCancellationShield { () throws(DomainError<WindowServerReason>) in
                    try driver.focusKeyWindow(serial, windowID, frontOptions)
                    try accessor.performRaise(windowID, pid)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element == WindowServerReason { fileprivate static func ~= (reasons: Self, error: DomainError<WindowServerReason>) -> Bool { reasons.contains(error.reason) } }

extension CGAffineTransform { package static var quartzToAppKit: Self { Self(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGDisplayBounds(CGMainDisplayID()).height) } }
