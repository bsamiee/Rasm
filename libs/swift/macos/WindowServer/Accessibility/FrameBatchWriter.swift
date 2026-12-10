public import CoreGraphics
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteLane: Int, Hashable, Sendable, CaseIterable {
    case ordinary = 0
    case park = 1
    case closing = 2
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FrameWriteRequest: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let pid: pid_t
    public let targetFrame: CGRect
    public let lane: WriteLane
    public let mode: FrameWriteMode?

    // --- [INITIALIZATION]

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        targetFrame: CGRect,
        lane: WriteLane = .ordinary,
        mode: FrameWriteMode? = nil,
    ) {
        self.windowID = windowID
        self.pid = pid
        self.targetFrame = targetFrame
        self.lane = lane
        self.mode = mode
    }
}

package struct FrameBatchReport: Equatable, Sendable {
    package let applied: [CGWindowID: CGRect]
    package let skippedStale: Set<CGWindowID>
    package let failures: [CGWindowID: WindowServerError]

    package init(
        applied: [CGWindowID: CGRect] = [:],
        skippedStale: Set<CGWindowID> = [],
        failures: [CGWindowID: WindowServerError] = [:],
    ) {
        self.applied = applied
        self.skippedStale = skippedStale
        self.failures = failures
    }

    package func merging(_ other: Self) -> Self {
        Self(
            applied: applied.merging(other.applied) { _, rhs in rhs },
            skippedStale: skippedStale.union(other.skippedStale),
            failures: failures.merging(other.failures) { _, rhs in rhs },
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class LockedWindowGenerationMap: Sendable {
    private let state = Mutex<[CGWindowID: UInt64]>([:])

    public init() {}

    @discardableResult
    public func advance(windowID: CGWindowID) -> UInt64 {
        state.withLock { generations in
            let next = generations[windowID, default: 0] &+ 1
            generations[windowID] = next
            return next
        }
    }

    public func current(windowID: CGWindowID) -> UInt64 {
        state.withLock { generations in generations[windowID, default: 0] }
    }

    public func isCurrent(windowID: CGWindowID, generation: UInt64) -> Bool {
        state.withLock { generations in generations[windowID, default: 0] == generation }
    }

    public func remove(windowID: CGWindowID) {
        _ = state.withLock { generations in generations.removeValue(forKey: windowID) }
    }
}

package final class FrameBatchWriter: Sendable {
    // --- [MAILBOX]

    private struct QueuedWrite: Sendable {
        let request: FrameWriteRequest
        let generation: UInt64
    }

    private struct MailboxState: Sendable {
        var lanes: InlineArray<3, [CGWindowID: QueuedWrite]> = [[:], [:], [:]]
    }

    // --- [PROPERTIES]

    private let mailbox = Mutex(MailboxState())
    package let generations: LockedWindowGenerationMap
    private let accessor: AXWindowAccess
    private let ownWindows: OwnWindowRegistry?
    private let policy: FrameWritePolicy
    private let isAssistiveTechnologyActive: @Sendable () async -> Bool

    // --- [INITIALIZATION]

    package init(
        accessor: AXWindowAccess,
        ownWindows: OwnWindowRegistry? = nil,
        policy: FrameWritePolicy = .default,
        generations: LockedWindowGenerationMap = LockedWindowGenerationMap(),
        isAssistiveTechnologyActive: @escaping @Sendable () async -> Bool = FrameWriter.systemAssistiveTechnologyActive,
    ) {
        self.accessor = accessor
        self.ownWindows = ownWindows
        self.policy = policy
        self.generations = generations
        self.isAssistiveTechnologyActive = isAssistiveTechnologyActive
    }

    // --- [ENQUEUE]

    package func enqueue(_ request: FrameWriteRequest) {
        let generation = generations.advance(windowID: request.windowID)
        mailbox.withLock { state in
            state.lanes[request.lane.rawValue][request.windowID] = QueuedWrite(request: request, generation: generation)
        }
    }

    package func enqueue(_ requests: Span<FrameWriteRequest>) {
        let count = requests.count
        guard count > 0 else { return }
        mailbox.withLock { state in
            for index in requests.indices {
                let request = requests[index]
                let generation = generations.advance(windowID: request.windowID)
                state.lanes[request.lane.rawValue][request.windowID] = QueuedWrite(request: request, generation: generation)
            }
        }
    }

    package func enqueue(_ requests: [FrameWriteRequest]) {
        enqueue(requests.span)
    }

    package var pendingCount: Int {
        mailbox.withLock { state in
            WriteLane.allCases.map { lane in state.lanes[lane.rawValue].count }.reduce(0, +)
        }
    }

    // --- [FLUSH]

    package func flush() async -> FrameBatchReport {
        let drained = drainMailbox()
        guard !drained.isEmpty else { return FrameBatchReport() }

        let initialStale = Set(
            drained
                .filter { entry in !generations.isCurrent(windowID: entry.request.windowID, generation: entry.generation) }
                .map(\.request.windowID)
        )
        let currentEntries = drained.filter { entry in !initialStale.contains(entry.request.windowID) }

        enum DispatchedEntry: Sendable {
            case ownApplied(CGWindowID, CGRect)
            case ownSkipped(CGWindowID)
            case ownFailed(CGWindowID, WindowServerError)
            case external(QueuedWrite)
        }

        let dispatched: [DispatchedEntry] =
            if let ownWindows, !currentEntries.isEmpty {
                await MainActor.run { [generations] in
                    currentEntries.map { entry in
                        guard ownWindows.contains(windowID: entry.request.windowID) else {
                            return .external(entry)
                        }
                        guard generations.isCurrent(windowID: entry.request.windowID, generation: entry.generation) else {
                            return .ownSkipped(entry.request.windowID)
                        }
                        return ownWindows.setFrame(entry.request.targetFrame, for: entry.request.windowID)
                            ? .ownApplied(entry.request.windowID, entry.request.targetFrame)
                            : .ownFailed(
                                entry.request.windowID,
                                WindowServerError(subject: "own window \(entry.request.windowID)", reason: .absent),
                            )
                    }
                }
            } else {
                currentEntries.map { entry in .external(entry) }
            }

        let ownReport = FrameBatchReport(
            applied: Dictionary(
                dispatched.compactMap { item -> (CGWindowID, CGRect)? in
                    guard case .ownApplied(let wid, let rect) = item else { return nil }
                    return (wid, rect)
                },
                uniquingKeysWith: { _, rhs in rhs },
            ),
            skippedStale: initialStale.union(
                dispatched.compactMap { item -> CGWindowID? in
                    guard case .ownSkipped(let wid) = item else { return nil }
                    return wid
                }
            ),
            failures: Dictionary(
                dispatched.compactMap { item -> (CGWindowID, WindowServerError)? in
                    guard case .ownFailed(let wid, let error) = item else { return nil }
                    return (wid, error)
                },
                uniquingKeysWith: { _, rhs in rhs },
            ),
        )
        let externalEntries = dispatched.compactMap { item -> QueuedWrite? in
            guard case .external(let entry) = item else { return nil }
            return entry
        }
        var report = ownReport

        for (pid, entries) in Dictionary(grouping: externalEntries, by: \.request.pid) {
            report = report.merging(await applyBatchForPID(pid, entries: entries))
        }

        return report
    }

    // --- [PRIVATE_HELPERS]

    private func drainMailbox() -> [QueuedWrite] {
        mailbox.withLock { state in
            WriteLane.allCases.reversed().flatMap { lane -> [QueuedWrite] in
                let bucket = state.lanes[lane.rawValue]
                state.lanes[lane.rawValue].removeAll(keepingCapacity: true)
                return bucket.values.sorted(using: KeyPathComparator(\.request.windowID))
            }
        }
    }

    private func applyBatchForPID(_ pid: pid_t, entries: [QueuedWrite]) async -> FrameBatchReport {
        do throws(WindowServerError) {
            return try await FrameWriter.withSuspendedEnhancedUserInterface(
                for: pid,
                accessor: accessor,
                shouldSuspend: policy.suspendEnhancedUserInterface,
                isAssistiveTechnologyActive: isAssistiveTechnologyActive,
            ) { () throws(WindowServerError) -> FrameBatchReport in
                var applied: [CGWindowID: CGRect] = [:]
                var skippedStale: Set<CGWindowID> = []
                var failures: [CGWindowID: WindowServerError] = [:]
                for entry in entries {
                    let windowID = entry.request.windowID
                    guard generations.isCurrent(windowID: windowID, generation: entry.generation) else {
                        skippedStale.insert(windowID)
                        continue
                    }
                    do throws(WindowServerError) {
                        applied[windowID] = try FrameWriter.writeAttributesAndVerify(
                            entry.request.targetFrame,
                            to: windowID,
                            pid: pid,
                            accessor: accessor,
                            mode: entry.request.mode ?? policy.mode,
                            verifyReadBack: policy.verifyReadBack,
                            tolerance: policy.readBackTolerance,
                        )
                    } catch {
                        failures[windowID] = error
                    }
                }
                return FrameBatchReport(applied: applied, skippedStale: skippedStale, failures: failures)
            }
        } catch {
            let failures = Dictionary(
                entries.map { entry in (entry.request.windowID, error) },
                uniquingKeysWith: { _, rhs in rhs },
            )
            return FrameBatchReport(failures: failures)
        }
    }
}
