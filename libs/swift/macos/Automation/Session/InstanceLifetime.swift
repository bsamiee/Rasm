internal import Errors
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Diagnostics
internal import Foundation
internal import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

extension RunningApplication {
    func lifetime<C: Clock<Duration> & Sendable>(clock: C) -> some AsyncSequence<InstanceState, Never> & Sendable {
        let (terminated, terminating) = AsyncStream<Bool>.makeStream()
        let pid = process.pid
        let workspace = NSWorkspace.shared
        let token = workspace.notificationCenter.addObserver(of: workspace, for: NSWorkspace.DidTerminateApplicationMessage.self) { message in
            guard message.application.processIdentifier == pid else { return }
            terminating.yield(true)
            terminating.finish()
        }
        terminating.onTermination = { _ in NSWorkspace.shared.notificationCenter.removeObserver(token) }
        if application.isTerminated {
            terminating.yield(true)
            terminating.finish()
        }
        let reportLookup: @Sendable () -> Result<CrashReport, DomainError<DiagnosticReason>>? = { [process] in
            let read = CrashReport.reports(limit: 1) { report in report.isWritten(by: process) }
            if let failure = read.failures.first { return .failure(failure) }
            return read.reports.first.map(Result.success)
        }
        return InstanceState.lifetime(
            exits: process.exits(),
            terminated: terminated,
            subject: "Exit events of \(displayName)",
            reportLookup: reportLookup,
            clock: clock,
        )
    }
}

extension InstanceState {
    // --- [LIFETIME]

    static func lifetime<E: AsyncSequence<Result<ProcessExit, Errno>, Never> & Sendable, T: AsyncSequence<Bool, Never> & Sendable, C: Clock<Duration> & Sendable>(
        exits: E,
        terminated: T,
        subject: String,
        reportLookup: @escaping @Sendable () -> Result<CrashReport, DomainError<DiagnosticReason>>?,
        clock: C,
    ) -> AsyncStream<InstanceState> {
        let observed = terminated.filter(\.self).map { _ in Result<ProcessExit, Errno>.success(.unobserved(nil)) }
        let (stream, continuation) = AsyncStream<InstanceState>.makeStream()
        let task = Task {
            defer { continuation.finish() }
            guard let terminal = await merge(exits, observed).first(where: { _ in true }) else { return }
            let resolvedExit: ProcessExit
            switch terminal {
                case .success(let exit):
                    resolvedExit = exit
                case .failure(let error):
                    continuation.yield(.failed(failure: DomainError<AutomationReason>(subject: subject, reason: .system(error))))
                    return
            }
            let pending = Self.exited(termination: Termination(exit: resolvedExit, report: nil))
            continuation.yield(pending)
            let reportWindow = [Duration.zero] + (0..<3).map { attempt in Duration.milliseconds(250 * (1 << attempt)) }
            for delay in reportWindow {
                if delay > .zero {
                    do { try await clock.sleep(for: delay) } catch { return }
                }
                if let found = reportLookup() {
                    continuation.yield(.exited(termination: Termination(exit: resolvedExit, report: found)))
                    return
                }
            }
            continuation.yield(pending)
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
