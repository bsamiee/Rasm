private import Concurrency
private import CoreServices.CarbonCore
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

open class AsyncScriptCommand: NSScriptCommand {
    @MainActor private static var pending: [ObjectIdentifier: (command: NSScriptCommand, task: Task<Void, Never>)]? = [:]

    open func prepare() throws(any Error) -> @MainActor @Sendable () async throws(any Error) -> Void { throw CocoaError(.featureUnsupported) }

    public override final func performDefaultImplementation() -> Any? {
        do {
            let action = try prepare()
            let id = ObjectIdentifier(self)
            try CocoaError.require(Thread.isMainThread, CocoaError(.featureUnsupported))
            try MainActor.assumeIsolated {
                let command = try CocoaError.require(NSScriptCommand.current(), or: CocoaError(.featureUnsupported))
                try CocoaError.require(ObjectIdentifier(command) == id && Self.pending != nil && Self.pending?[id] == nil, CocoaError(.featureUnsupported))
                command.suspendExecution()
                let task = Task<Void, Never> { @MainActor in
                    let outcome = await Result { () async throws(any Error) in
                        try Task.checkCancellation()
                        try await action()
                    }
                    Self.pending?.removeValue(forKey: id)?.command.finish(outcome)
                }
                Self.pending?[id] = (command, task)
            }
        } catch { report(error, fallback: Int(errAEWrongDataType)) }
        return nil
    }

    @MainActor static func endSession() {
        let suspended = pending.take()
        suspended?.values.forEach { command, task in
            task.cancel()
            command.finish(.failure(CancellationError()))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSScriptCommand {
    fileprivate func finish(_ outcome: Result<Void, any Error>) {
        do { try outcome.get() } catch { report(error, fallback: Int(errAEEventFailed)) }
        resumeExecution(withResult: nil)
    }

    fileprivate func report(_ error: any Error, fallback: Int) {
        let failure = error as NSError
        scriptErrorNumber =
            switch failure.domain {
            case _ where error.isCancellation: Int(userCanceledErr)
            case NSOSStatusErrorDomain: failure.code
            case NSCocoaErrorDomain where failure.code == CocoaError.featureUnsupported.rawValue: Int(errAEEventNotHandled)
            default: fallback
            }
        scriptErrorString = error.localizedDescription
    }
}
