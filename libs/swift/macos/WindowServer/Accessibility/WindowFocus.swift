package import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct FocusVerification: Hashable, Sendable {
    public static let standard = Self()

    public let timeout: Duration
    public let interval: Duration

    public init(timeout: Duration = .milliseconds(250), interval: Duration = .milliseconds(16)) { (self.timeout, self.interval) = (max(.zero, timeout), max(.milliseconds(1), interval)) }

    fileprivate func confirm(
        clock: some Clock<Duration>, _ confirmed: @escaping @Sendable (_ remaining: (@Sendable () -> Duration)?) async throws(WindowServerError) -> Bool
    ) async throws(WindowServerError) {
        let settled: Bool
        switch timeout {
        case .zero: settled = try await confirmed(nil)
        default:
            let deadline = clock.now.advanced(by: timeout)
            let remaining: @Sendable () -> Duration = { clock.now.duration(to: deadline) }
            settled =
                try await Task.withDeadline(deadline, clock: clock) { [interval] () async throws(WindowServerError) -> Bool in
                    try await confirmed(remaining)
                        ? remaining() > .zero
                        : try await AsyncTimerSequence(interval: interval, clock: clock).map { _ in
                            await Result { () async throws(WindowServerError) -> Bool in try await confirmed(remaining) && remaining() > .zero }
                        }.first { (outcome: Result<Bool, WindowServerError>) in outcome[case: \.success] != false }?.get() ?? false
                } ?? false
        }
        switch (settled, Task.isCancelled) {
        case (_, true): throw .init(.cancelled)
        case (false, false): throw .init(.refused)
        case (true, false): ()
        }
    }
}

package struct FocusDriver: Sendable {
    package static let skyLight = Self(
        serial: ProcessSerial.of, postHandoff: { serial throws(WindowServerError) in try serial.postFocusHandoff() },
        focusKeyWindow: { serial, windowID, options throws(WindowServerError) in try serial.focusKeyWindow(windowID, options: options) })

    package let serial: @Sendable (pid_t) -> ProcessSerial?
    package let postHandoff: @Sendable (ProcessSerial) throws(WindowServerError) -> Void
    package let focusKeyWindow: @Sendable (ProcessSerial, CGWindowID, ProcessSerial.FrontOptions) throws(WindowServerError) -> Void

    package func focus(
        _ windowID: CGWindowID, of pid: pid_t, through access: AXWindowAccess, handoff: Duration? = nil, options: ProcessSerial.FrontOptions = .causedByUser,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let remote: pid_t? = try await WindowServerError.catching {
            try Task.checkCancellation()
            return pid == getpid()
                ? try await MainActor.run { () throws(any Error) -> pid_t? in
                    try Task.checkCancellation()
                    switch NSApp?.window(withWindowNumber: Int(windowID)) {
                    case let window?:
                        window.makeKeyAndOrderFront(nil)
                        _ = NSRunningApplication.current.activate(options: options.contains(.allWindows) ? .activateAllWindows : [])
                        return nil
                    case nil: return pid
                    }
                } : pid
        }
        switch remote {
        case nil: ()
        case let pid?:
            let serial: ProcessSerial =
                switch self.serial(pid) {
                case let serial?: serial
                case nil: throw .init(.noSuchProcess)
                }
            try await WindowServerError.catching {
                try Task.checkCancellation()
                switch handoff {
                case let settle?:
                    try postHandoff(serial)
                    try await clock.sleep(for: settle)
                case nil: ()
                }
                try Task.checkCancellation()
            }
            try await access.perform(pid: pid, priority: .high) { [focusKeyWindow] () throws(WindowServerError) in
                try withTaskCancellationShield { () throws(WindowServerError) in
                    try focusKeyWindow(serial, windowID, options)
                    try access.performRaise(windowID, pid)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRunningApplication {
    package static func request(_ pid: pid_t, _ action: (NSRunningApplication) -> Bool) throws(WindowServerError) {
        let running = NSRunningApplication(processIdentifier: pid).flatMap { application in application.isTerminated ? nil : application }
        switch running.map(action) {
        case .some(true): ()
        case .some(false): throw .init(.refused)
        case nil: throw .init(.noSuchProcess)
        }
    }
}

extension ServerConnection {
    @MainActor private static func isFrontmost(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    public func focus(
        _ window: WindowRecord, raisingAllWindows: Bool = false, handoffDelay: Duration? = nil, verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        try WindowServerError.catching { try Task.checkCancellation() }
        let target = try currentWindow(matching: window)
        let (id, pid) = (target.id, target.ownerPID)
        try NSRunningApplication.request(pid) { application in !application.isHidden || application.unhide() }
        switch target.tags.contains(.minimized) ? id : nil {
        case let minimized?: try await windowAccess.perform(pid: pid) { [windowAccess] () throws(WindowServerError) in try windowAccess.writeFrameAttribute(.minimized, .bool(false), minimized, pid) }
        case nil: ()
        }
        try await FocusDriver.skyLight.focus(id, of: pid, through: windowAccess, handoff: handoffDelay, options: raisingAllWindows ? [.allWindows, .causedByUser] : .causedByUser, clock: clock)
        try await verification.confirm(clock: clock) { [self] remaining async throws(WindowServerError) -> Bool in
            await Self.isFrontmost(pid) ? (try await focusedWindow(of: pid, within: remaining) == id ? await Self.isFrontmost(pid) : false) : false
        }
    }

    public func activateApplication(
        _ pid: pid_t, raisingAllWindows: Bool = false, verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        try NSRunningApplication.request(pid) { application in application.isActive || application.activate(options: raisingAllWindows ? .activateAllWindows : []) }
        try await verification.confirm(clock: clock) { _ in await Self.isFrontmost(pid) }
    }

    public func focusedWindow(of pid: pid_t) async throws(WindowServerError) -> CGWindowID? { try await focusedWindow(of: pid, within: nil) }

    public func focusedWindowChanges(of pid: pid_t) async throws(WindowServerError) -> some AsyncSequence<Result<CGWindowID?, WindowServerError>, Never> & Sendable {
        try await workers.worker(for: pid).notifications(for: [.focusedWindowChanged]).map(\.window)
    }

    private func focusedWindow(of pid: pid_t, within remaining: (@Sendable () -> Duration)?) async throws(WindowServerError) -> CGWindowID? {
        let worker = try workers.worker(for: pid)
        return try await worker.perform(priority: .high) { () throws(WindowServerError) -> CGWindowID? in
            let application = worker.application
            let allowance = remaining?()
            func proceeds(_ answer: AXError) throws(WindowServerError) -> Bool {
                switch answer {
                case .success: return true
                case .noValue: return false
                default:
                    let failure = WindowServerError(answer, process: pid)
                    return switch (failure.reason, allowance) {
                    case (.unanswered, _?): false
                    default: throw failure
                    }
                }
            }
            func focused() throws(WindowServerError) -> CGWindowID? {
                let (answer, value) = application.rawAttribute(.focusedWindow)
                return try proceeds(answer) ? value.flatMap(AXUIElement.decode)?.drawingWindowID : nil
            }
            return switch allowance {
            case let allowance? where allowance <= .zero: nil
            case let allowance?: try proceeds(worker.bounded(application, within: allowance)) ? focused() : nil
            case nil: try focused()
            }
        }
    }
}
