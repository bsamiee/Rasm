internal import AccessibilityControl
package import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Processes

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
                    let attempts = chain(CollectionOfOne(()).async, AsyncTimerSequence(interval: interval, clock: clock).map { _ in () })
                    return try await attempts.map { _ in await Result { () async throws(WindowServerError) -> Bool in try await confirmed(remaining) && remaining() > .zero } }.first { outcome in
                        switch outcome {
                        case .success(false): false
                        case .success(true), .failure: true
                        }
                    }?.get() ?? false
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

struct FocusDriver: Sendable {
    static let skyLight = Self(
        serial: ProcessSerial.of, postKeyFocus: { serial, windowID, isGained throws(WindowServerError) in try serial.postKeyFocus(windowID, gained: isGained) },
        focusKeyWindow: { serial, windowID, options, clicks throws(WindowServerError) in try serial.focusKeyWindow(windowID, options: options, clicking: clicks) })

    let serial: @Sendable (pid_t) -> ProcessSerial?
    let postKeyFocus: @Sendable (ProcessSerial, CGWindowID, _ isGained: Bool) throws(WindowServerError) -> Void
    let focusKeyWindow: @Sendable (ProcessSerial, CGWindowID, ProcessSerial.FrontOptions, _ clicks: Bool) throws(WindowServerError) -> Void

    func focus(
        _ windowID: CGWindowID, of pid: pid_t, through access: WindowAccess, raises: Bool = true, replacing previous: CGWindowID? = nil, handoff: Duration? = nil,
        options: ProcessSerial.FrontOptions = .causedByUser, clicking: Bool = true, clock: some Clock<Duration> = ContinuousClock(),
        validating: @escaping @Sendable (CGWindowID) throws(WindowServerError) -> Void = { _ in }
    ) async throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let serial: ProcessSerial =
            switch self.serial(pid) {
            case let serial?: serial
            case nil: throw .noSuchProcess
            }
        func focus() async throws(WindowServerError) {
            try await access.perform(pid: pid, priority: .high, call: .action) { () throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try validating(windowID)
                try withTaskCancellationShield { () throws(WindowServerError) in
                    switch handoff {
                    case .some: try postKeyFocus(serial, windowID, true)
                    case nil: ()
                    }
                    do throws(WindowServerError) { try focusKeyWindow(serial, windowID, options, clicking) } catch where handoff != nil { throw error.afterSubmission }
                    switch raises {
                    case true:
                        do throws(WindowServerError) { try access.send(.raise, windowID, pid) } catch { throw error.afterSubmission }
                    case false: ()
                    }
                }
            }
        }
        switch (handoff, previous) {
        case (let delay?, let old?) where old != windowID:
            _ = try access.workers?(pid)
            try validating(old)
            try validating(windowID)
            try WindowServerError.checkCancellation()
            try postKeyFocus(serial, old, false)
            try await withTaskCancellationShield { () async throws(WindowServerError) in
                do throws(WindowServerError) {
                    try await WindowServerError.catching { try await clock.sleep(for: delay) }
                    try await focus()
                } catch { throw error.afterSubmission }
            }
        case (let delay?, _):
            try await WindowServerError.catching { try await clock.sleep(for: delay) }
            try await focus()
        case (nil, _): try await focus()
        }
    }
}

final class FocusObservation: Sendable {
    let ready = Deferred<(ProcessRequests, NotificationStream), WindowServerError>()
    let task: Task<Void, Never>

    init(of pid: pid_t, in client: AccessibilityClient, ended: @escaping @Sendable () -> Void) {
        task = Task { [ready] in
            defer { ended() }
            do throws(AccessibilityError) {
                try AccessibilityError.checkCancellation()
                let worker = try client.worker(for: pid)
                let events = try await worker.notifications(for: [.focusedWindowChanged])
                defer { await events.close() }
                try await withTaskCancellationHandler { () async throws(AccessibilityError) in
                    try AccessibilityError.checkCancellation()
                    ready.resolve((worker, events))
                    _ = await events.detached.outcome()
                } onCancel: {
                    events.finish(throwing: .cancelled)
                }
            } catch { ready.resolve(with: .failure(WindowServerError(error))) }
        }
    }

    deinit { task.cancel() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRunningApplication {
    fileprivate static func running(_ pid: pid_t) throws(WindowServerError) -> NSRunningApplication {
        switch NSRunningApplication(processIdentifier: pid) {
        case let application? where !application.isTerminated: application
        default: throw .noSuchProcess
        }
    }

    package static func request(_ pid: pid_t, _ action: (NSRunningApplication) -> Bool) throws(WindowServerError) {
        switch action(try running(pid)) {
        case true: ()
        case false: throw .refused
        }
    }
}

extension ProcessSerial.FrontOptions {
    fileprivate init(raisingAllWindows: Bool) {
        self =
            switch raisingAllWindows {
            case true: [.allWindows, .causedByUser]
            case false: .causedByUser
            }
    }

    fileprivate var applicationOptions: NSApplication.ActivationOptions {
        switch contains(.allWindows) {
        case true: .activateAllWindows
        case false: []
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
        let access = try windowAccess.incumbent(for: pid)
        let worker: ProcessRequests =
            switch try access.workers?(pid) {
            case let worker?: worker
            case nil: throw .noSuchProcess
            }
        let application = try NSRunningApplication.running(pid)
        let isUnclicked = unclicked.match(executable: application.executableURL, name: application.localizedName)
        let hidden = application.isHidden
        switch hidden {
        case true where !application.unhide() && application.isHidden: throw .refused
        default: ()
        }
        do throws(WindowServerError) {
            switch target.isMinimized {
            case true?:
                try await access.perform(pid: pid, call: .action) { [self] () throws(WindowServerError) in
                    _ = try currentWindow(matching: target)
                    try access.send(.system(.unminimize), id, pid)
                }
            default: ()
            }
        } catch where hidden { throw error.afterSubmission }
        do throws(WindowServerError) {
            let previous: CGWindowID? =
                switch handoffDelay {
                case .some: try await focusedWindow(through: worker)
                case nil: nil
                }
            let options = ProcessSerial.FrontOptions(raisingAllWindows: raisingAllWindows)
            try await FocusDriver.skyLight.focus(id, of: pid, through: access, raises: raises, replacing: previous, handoff: handoffDelay, options: options, clicking: !isUnclicked, clock: clock) { candidate throws(WindowServerError) in
                switch candidate {
                case id: _ = try self.currentWindow(matching: target)
                case _ where try self.window(id: candidate, reading: [])?.ownerPID == pid: ()
                default: throw .absent
                }
            }
        } catch where hidden || target.isMinimized == true { throw error.afterSubmission }
        do throws(WindowServerError) {
            try await verification.confirm(clock: clock) { [self] remaining async throws(WindowServerError) -> Bool in
                switch await Self.isFrontmost(pid) {
                case true where try await focusedWindow(through: worker, within: remaining) == id: await Self.isFrontmost(pid)
                default: false
                }
            }
        } catch { throw error.afterSubmission }
    }

    public func activateApplication(
        _ pid: pid_t, raisingAllWindows: Bool = false, verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        try requireOpen()
        let instance = try WindowServerError.catching { try ProcessInstance(of: pid) }
        let options = ProcessSerial.FrontOptions(raisingAllWindows: raisingAllWindows)
        let sent =
            try ProcessSerial.of(pid).map { serial throws(WindowServerError) in
                do throws(WindowServerError) {
                    try serial.setFront(options: options)
                    return true
                } catch where error == WindowServerError(CGError.notImplemented) { return false }
            } ?? false
        switch (instance.hasExited, sent) {
        case (true, true): throw WindowServerError.noSuchProcess.afterSubmission
        case (true, false): throw .noSuchProcess
        case (false, false): try NSRunningApplication.request(pid) { $0.isActive || $0.activate(options: options.applicationOptions) }
        case (false, true): ()
        }
        do throws(WindowServerError) {
            try await verification.confirm(clock: clock) { _ async throws(WindowServerError) in
                switch instance.hasExited {
                case true: throw .noSuchProcess
                case false: await Self.isFrontmost(pid)
                }
            }
        } catch { throw error.afterSubmission }
    }

    public func focusedWindow(of pid: pid_t) async throws(WindowServerError) -> CGWindowID? {
        try requireOpen()
        return try await focusedWindow(through: WindowServerError.catching { try accessibility.worker(for: pid) })
    }

    public func focusedWindowChanges(of pid: pid_t) async throws(WindowServerError) -> some AsyncSequence<Result<CGWindowID?, WindowServerError>, Never> & Sendable {
        try WindowServerError.checkCancellation()
        let observation = try observeFocus(of: pid)
        let (worker, events) = try await observation.ready.value()
        try requireOpen()
        return events.results().map { [weak self, observation] outcome in
            switch (self, observation.task.isCancelled) {
            case (let connection?, false):
                let result = await Result { () async throws(WindowServerError) -> CGWindowID? in
                    let event = try outcome.mapError(WindowServerError.init).get()
                    return try await connection.focusedWindow(after: event, through: worker)
                }
                return Result { () throws(WindowServerError) -> CGWindowID? in
                    try connection.requireOpen()
                    return try result.get()
                }
            default: return .failure(.cancelled)
            }
        }
    }

    private func focusedWindow(after event: ElementNotification<AXElementHandle>, through worker: ProcessRequests) async throws(WindowServerError) -> CGWindowID? {
        let source: Element? =
            switch event.element {
            case event.target: nil
            default: try WindowServerError.catching { try accessibility.element(event.rawValue) }
            }
        switch source {
        case let element? where element.process == worker.identity || element.owner == worker.identity:
            switch try await projectedWindow(for: element, reading: [], priority: .high) {
            case let window? where window.ownerPID == worker.pid: return window.id
            default: break
            }
        default: break
        }
        return try await focusedWindow(through: worker)
    }

    private func focusedWindow(through worker: ProcessRequests, within remaining: (@Sendable () -> Duration)? = nil) async throws(WindowServerError) -> CGWindowID? {
        func allowance() throws(WindowServerError) -> Duration? {
            switch (remaining?(), worker.policy.messagingTimeout) {
            case (let time?, _) where time <= .zero: throw .unanswered
            case (let time?, .zero): time
            case (let time?, let limit): min(time, limit)
            case (nil, _): nil
            }
        }
        let application = Element(element: worker.application, client: accessibility, process: worker.identity)
        do throws(WindowServerError) {
            let timeout = try allowance()
            let focused = try await WindowServerError.catching { try await application.focusedWindow(priority: .high, timeout: timeout) }
            let record = try await projectedWindow(for: focused, reading: [], priority: .high, timeout: allowance())
            _ = try WindowServerError.catching { try application.receiver() }
            switch record {
            case let window? where window.ownerPID == worker.pid: return window.id
            default: return nil
            }
        } catch where error.isAbsent || (error.cause == .unanswered && remaining != nil) { return nil }
    }
}
