internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct FocusVerification: Hashable, Sendable {
    public static let standard = Self()

    public let timeout: Duration
    public let interval: Duration

    public init(timeout: Duration = .milliseconds(250), interval: Duration = .zero) { (self.timeout, self.interval) = (max(.zero, timeout), interval) }

    func confirm(clock: some Clock<Duration>, _ confirmed: @escaping @Sendable (_ remaining: Duration?) async throws(WindowServerError) -> Bool) async throws(WindowServerError) {
        let deadline = clock.now.advanced(by: timeout)
        let isSettled =
            try await timeout == .zero
            ? confirmed(nil)
            : clock.poll(until: deadline, every: interval) { () async throws(WindowServerError) in
                switch clock.now.duration(to: deadline) {
                case ...Duration.zero: nil
                case let remaining: try await confirmed(remaining) && clock.now < deadline ? true : nil
                }
            } ?? false
        try WindowServerError.checkCancellation()
        try WindowServerError.require(isSettled, .refused)
    }
}

@MemberwiseInit(.public) public struct ApplicationMatcher: Hashable, Codable, Sendable {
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

struct FocusTransfer: Sendable {
    private enum Step: Sendable {
        case send(WindowAccess.Action)
        case gainKeyFocus
        case setFront
        case click
    }

    static let skyLight = Self(
        serial: ProcessSerial.of, postKeyFocus: { serial, windowID, isGained throws(WindowServerError) in try serial.postKeyFocus(windowID, gained: isGained) },
        setFront: { serial, windowID, options throws(WindowServerError) in try serial.setFront(windowID: windowID, options: options) },
        click: { serial, windowID throws(WindowServerError) in try serial.click(windowID) })

    let serial: @Sendable (pid_t) -> ProcessSerial?
    let postKeyFocus: @Sendable (ProcessSerial, CGWindowID, _ isGained: Bool) throws(WindowServerError) -> Void
    let setFront: @Sendable (ProcessSerial, CGWindowID, ProcessSerial.FrontOptions) throws(WindowServerError) -> Void
    let click: @Sendable (ProcessSerial, CGWindowID) throws(WindowServerError) -> Void

    func focus(
        _ windowID: CGWindowID, of pid: pid_t, through access: WindowAccess, restores: Bool = false, raises: Bool = true, replacing previous: CGWindowID? = nil, handoff: Duration? = nil,
        options: ProcessSerial.FrontOptions = .causedByUser, clicking: Bool = true, clock: some Clock<Duration> = ContinuousClock(),
        validating: @escaping @Sendable (CGWindowID) throws(WindowServerError) -> Void = { _ in }
    ) async throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let serial = try WindowServerError.require(self.serial(pid), or: .noSuchProcess)
        let steps: [Step?] = [restores ? .send(.system(.unminimize)) : nil, handoff.map { _ in .gainKeyFocus }, .setFront, clicking ? .click : nil, raises ? .send(.raise) : nil]
        func focus() async throws(WindowServerError) {
            try await access.perform(pid: pid, priority: .high, call: .action) { () throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try validating(windowID)
                try withTaskCancellationShield { () throws(WindowServerError) in
                    try steps.compacted().enumerated().forEach { applied, step throws(WindowServerError) in
                        do throws(WindowServerError) {
                            switch step {
                            case .send(let action): try access.send(action, windowID, pid)
                            case .gainKeyFocus: try postKeyFocus(serial, windowID, true)
                            case .setFront: try setFront(serial, windowID, options)
                            case .click: try click(serial, windowID)
                            }
                        } catch { throw applied == 0 ? error : error.afterSubmission }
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
    let ready = Deferred<(ProcessRequests, NotificationStream<AXElementHandle>), WindowServerError>()
    let task: Task<Void, Never>

    init(of pid: pid_t, in client: AccessibilityClient, ended: @escaping @Sendable () -> Void) {
        let start = client.currentInstant()
        task = Task { [ready] in
            defer { ended() }
            do throws(AccessibilityError) {
                try AccessibilityError.checkCancellation()
                let worker = try client.worker(for: pid)
                let events = try await worker.notifications(for: [.focusedWindowChanged], startingAt: start)
                defer { await events.close() }
                try await withTaskCancellationHandler { () async throws(AccessibilityError) in
                    try AccessibilityError.checkCancellation()
                    ready.resolve((worker, events))
                    _ = await events.ended.outcome()
                } onCancel: {
                    events.finish(throwing: .cancelled)
                }
            } catch { ready.resolve(with: .failure(WindowServerError(error))) }
        }
    }

    deinit { task.cancel() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func focus(
        _ window: WindowRecord, raises: Bool = true, options: ProcessSerial.FrontOptions = .causedByUser, handoffDelay: Duration? = nil,
        notClicking unclicked: ApplicationMatcher = ApplicationMatcher(), verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock(),
        whileCurrent isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let target = try currentWindow(matching: window)
        let (id, pid) = (target.id, target.ownerPID)
        let access = try windowAccess.incumbent(for: pid)
        let worker = try WindowServerError.require(access.workers?(pid), or: .noSuchProcess)
        let application = try Self.application(WindowServerError.require(worker.identity, or: .noSuchProcess))
        let isUnclicked = unclicked.match(executable: application.executableURL, name: application.localizedName)
        let isHidden = application.isHidden
        try WindowServerError.require(!application.isHidden || application.unhide() || !application.isHidden, .refused)
        do throws(WindowServerError) {
            let previous: CGWindowID? = try await handoffDelay == nil ? nil : focusedWindow(through: worker)
            try await FocusTransfer.skyLight.focus(
                id, of: pid, through: access, restores: target.isMinimized == true, raises: raises, replacing: previous, handoff: handoffDelay, options: options, clicking: !isUnclicked, clock: clock
            ) { candidate throws(WindowServerError) in
                try WindowServerError.require(isCurrent(), .cancelled)
                let occupant: WindowRecord? = try candidate == id ? self.currentWindow(matching: target) : self.window(id: candidate, reading: [])
                try WindowServerError.require(occupant?.ownerPID == pid, .absent)
            }
        } catch where isHidden { throw error.afterSubmission }
        do throws(WindowServerError) {
            try await verification.confirm(clock: clock) { [self] remaining async throws(WindowServerError) in
                let isFront = await Self.isFrontmost(pid)
                let focused = try await isFront ? focusedWindow(through: worker, within: remaining) : nil
                let remainsFront = await Self.isFrontmost(pid)
                return focused == id && remainsFront
            }
            try currentWindow(matching: target)
        } catch { throw error.afterSubmission }
    }

    public func activateApplication(
        _ instance: ProcessInstance, options: ProcessSerial.FrontOptions = .causedByUser, verifying verification: FocusVerification = .standard, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        try requireOpen()
        try instance.requireLiving()
        let serial = ProcessSerial.of(instance.pid)
        try instance.requireLiving()
        do throws(WindowServerError) { try WindowServerError.require(serial, or: .init(CGError.notImplemented)).setFront(options: options) } catch
            where error == WindowServerError(CGError.notImplemented)
        {
            try WindowServerError.require(options.isSubset(of: [.causedByUser, .allWindows]), .init(CGError.notImplemented))
            let application = try Self.application(instance)
            try WindowServerError.require(application.isActive || application.activate(options: options.contains(.allWindows) ? .activateAllWindows : []), .refused)
        }
        do throws(WindowServerError) {
            try await verification.confirm(clock: clock) { _ async throws(WindowServerError) in
                let isFront = await Self.isFrontmost(instance.pid)
                try instance.requireLiving()
                return isFront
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
            await Result { () async throws(WindowServerError) -> CGWindowID? in
                try WindowServerError.require(!observation.task.isCancelled, .cancelled)
                let connection = try WindowServerError.require(self, or: .cancelled)
                let focused = try await connection.focusedWindow(after: outcome.mapError(WindowServerError.init).get(), through: worker)
                try connection.requireOpen()
                return focused
            }
        }
    }

    @MainActor private static func isFrontmost(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    private static func application(_ process: ProcessInstance) throws(WindowServerError) -> NSRunningApplication {
        let application = NSRunningApplication(processIdentifier: process.pid)
        try process.requireLiving()
        return try WindowServerError.require(application, or: .noSuchProcess)
    }

    private func focusedWindow(after event: ElementNotification<AXElementHandle>, through worker: ProcessRequests) async throws(WindowServerError) -> CGWindowID? {
        let sender = try event.element == event.target ? nil : WindowServerError.catching { try accessibility.element(event.rawValue) }
        let projected: WindowRecord? =
            switch sender {
            case let element? where [element.process, element.owner].contains(worker.identity): try await projectedWindow(for: element, reading: [], priority: .high)
            case .some, nil: nil
            }
        return try await projected?.ownerPID == worker.pid ? projected?.id : focusedWindow(through: worker)
    }

    private func focusedWindow(through worker: ProcessRequests, within remaining: Duration? = nil) async throws(WindowServerError) -> CGWindowID? {
        let start = accessibility.currentInstant()
        let application = Element(element: worker.application, client: accessibility, process: worker.identity).requesting(priority: .high, timeout: remaining)
        do throws(WindowServerError) {
            let focused = try await WindowServerError.catching { try await application.focusedWindow() }
            let record = try await projectedWindow(for: focused, reading: [], priority: .high, timeout: remaining, startingAt: start)
            _ = try WindowServerError.catching { try application.receiver() }
            return record?.ownerPID == worker.pid ? record?.id : nil
        } catch where error.isAbsent || (remaining != nil && [.unanswered, .system(.timedOut)].contains(error)) { return nil }
    }
}
