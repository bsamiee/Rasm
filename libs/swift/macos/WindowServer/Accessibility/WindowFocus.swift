package import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct FocusVerification: Hashable, Sendable {
    public static let standard = Self()

    public let timeout: Duration
    public let interval: Duration

    public init(timeout: Duration = .milliseconds(250), interval: Duration = .milliseconds(16)) { (self.timeout, self.interval) = (max(.zero, timeout), max(.milliseconds(1), interval)) }

    func confirm(clock: some Clock<Duration>, _ confirmed: @escaping @Sendable (_ remaining: (@Sendable () -> Duration)?) async throws(WindowServerError) -> Bool) async throws(WindowServerError) {
        let settled: Bool
        switch timeout {
        case .zero: settled = try await confirmed(nil)
        default:
            let deadline = clock.now.advanced(by: timeout)
            let remaining: @Sendable () -> Duration = { clock.now.duration(to: deadline) }
            settled =
                try await Task.withDeadline(in: timeout, clock: clock) { [interval] () async throws(WindowServerError) -> Bool in
                    try await confirmed(remaining)
                        ? remaining() > .zero
                        : try await AsyncTimerSequence(interval: interval, clock: clock).map { _ in
                            await Result { () async throws(WindowServerError) -> Bool in try await confirmed(remaining) && remaining() > .zero }
                        }.first { (outcome: Result<Bool, WindowServerError>) in outcome[case: \.success] != false }?.get() ?? false
                } ?? false
        }
        switch (settled, Task.isCancelled) {
        case (_, true): throw .cancelled
        case (false, false): throw .refused
        case (true, false): ()
        }
    }
}

@MemberwiseInit(.public) public struct ApplicationSigns: Hashable, Sendable {
    public static let wine = Self(executables: ["wine"], folders: ["winetemp-"], names: ["wine"])

    public var executables: [String] = []
    public var folders: [String] = []
    public var names: [String] = []

    public func match(executable: URL?, name: String?) -> Bool {
        let opens = { (text: String, prefixes: [String]) -> Bool in prefixes.contains { prefix in text.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil } }
        return switch executable {
        case let file?: opens(file.lastPathComponent, executables) || file.deletingLastPathComponent().pathComponents.contains { folder in opens(folder, folders) }
        case nil: name.map { name in opens(name, names) } ?? false
        }
    }
}

package struct FocusDriver: Sendable {
    package static let skyLight = Self(
        serial: ProcessSerial.of, postKeyFocus: { serial, windowID, isGained throws(WindowServerError) in try serial.postKeyFocus(windowID, gained: isGained) },
        focusKeyWindow: { serial, windowID, options, clicks throws(WindowServerError) in try serial.focusKeyWindow(windowID, options: options, clicking: clicks) })

    package let serial: @Sendable (pid_t) -> ProcessSerial?
    package let postKeyFocus: @Sendable (ProcessSerial, CGWindowID, _ isGained: Bool) throws(WindowServerError) -> Void
    package let focusKeyWindow: @Sendable (ProcessSerial, CGWindowID, ProcessSerial.FrontOptions, _ clicks: Bool) throws(WindowServerError) -> Void

    package func focus(
        _ windowID: CGWindowID, of pid: pid_t, through access: AXWindowAccess, raises: Bool = true, replacing previous: CGWindowID? = nil, handoff: Duration? = nil,
        options: ProcessSerial.FrontOptions = .causedByUser, clicking: Bool = true, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let remote: pid_t? = try await WindowServerError.catching {
            try Task.checkCancellation()
            return pid == getpid()
                ? try await MainActor.run { () throws(any Error) -> pid_t? in
                    try Task.checkCancellation()
                    switch NSApp?.window(withWindowNumber: Int(windowID)) {
                    case let window?:
                        raises ? window.makeKeyAndOrderFront(nil) : window.makeKey()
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
                case nil: throw .noSuchProcess
                }
            try await WindowServerError.catching {
                try Task.checkCancellation()
                switch handoff {
                case let settle?:
                    _ = try previous.map { previous in try postKeyFocus(serial, previous, false) }
                    try await clock.sleep(for: settle)
                    try postKeyFocus(serial, windowID, true)
                case nil: ()
                }
                try Task.checkCancellation()
            }
            try await access.perform(pid: pid, priority: .high) { [focusKeyWindow] () throws(WindowServerError) in
                try withTaskCancellationShield { () throws(WindowServerError) in
                    try focusKeyWindow(serial, windowID, options, clicking)
                    switch raises {
                    case true: try access.performRaise(windowID, pid)
                    case false: ()
                    }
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
        case .some(false): throw .refused
        case nil: throw .noSuchProcess
        }
    }
}

extension ServerConnection {
    @MainActor private static func isFrontmost(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    public func focus(
        _ window: WindowRecord, raises: Bool = true, raisingAllWindows: Bool = false, handoffDelay: Duration? = nil, notClicking unclicked: ApplicationSigns = .wine,
        verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let target = try currentWindow(matching: window)
        let (id, pid) = (target.id, target.ownerPID)
        try NSRunningApplication.request(pid) { application in !application.isHidden || application.unhide() }
        switch target.tags.contains(.minimized) {
        case true: try await windowAccess.perform(pid: pid) { [windowAccess] () throws(WindowServerError) in try windowAccess.writeFrameAttribute(.minimized, .bool(false), id, pid) }
        case false: ()
        }
        let isUnclicked = NSRunningApplication(processIdentifier: pid).map { application in unclicked.match(executable: application.executableURL, name: application.localizedName) } ?? false
        let previous = handoffDelay == nil ? nil : try? await focusedWindow(of: pid, within: nil)
        try await FocusDriver.skyLight.focus(
            id, of: pid, through: windowAccess, raises: raises, replacing: previous == id ? nil : previous, handoff: handoffDelay,
            options: raisingAllWindows ? [.allWindows, .causedByUser] : .causedByUser, clicking: !isUnclicked, clock: clock)
        try await verification.confirm(clock: clock) { [self] remaining async throws(WindowServerError) -> Bool in
            await Self.isFrontmost(pid) ? (try await focusedWindow(of: pid, within: remaining) == id ? await Self.isFrontmost(pid) : false) : false
        }
    }

    public func activateApplication(
        _ pid: pid_t, raisingAllWindows: Bool = false, verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let options: ProcessSerial.FrontOptions = raisingAllWindows ? [.allWindows, .causedByUser] : .causedByUser
        let isFronted = ProcessSerial.of(pid).map { serial in (try? serial.setFront(options: options)) != nil } ?? false
        try NSRunningApplication.request(pid) { application in application.isActive || isFronted || application.activate(options: raisingAllWindows ? .activateAllWindows : []) }
        try await verification.confirm(clock: clock) { _ in await Self.isFrontmost(pid) }
    }

    public func focusedWindow(of pid: pid_t) async throws(WindowServerError) -> CGWindowID? { try await focusedWindow(of: pid, within: nil) }

    public func focusedWindowChanges(of pid: pid_t) async throws(WindowServerError) -> some AsyncSequence<Result<CGWindowID?, WindowServerError>, Never> & Sendable {
        try await accessibility.notifications(of: pid, for: [.focusedWindowChanged]).map(\.window)
    }

    private func focusedWindow(of pid: pid_t, within remaining: (@Sendable () -> Duration)?) async throws(WindowServerError) -> CGWindowID? {
        let worker = try accessibility.worker(for: pid)
        return try await worker.perform(priority: .high) { () throws(WindowServerError) -> CGWindowID? in
            let application = worker.application
            let allowance = remaining?()
            do throws(WindowServerError) {
                switch allowance {
                case let allowance? where allowance <= .zero: return nil
                case let allowance?: try worker.bounded(application, within: allowance).check(process: pid)
                case nil: ()
                }
                return try application.elements(.focusedWindow).first?.drawingWindowID
            } catch where error == .unanswered && allowance != nil { return nil }
        }
    }
}
