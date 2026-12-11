internal import AppKit
internal import AppleEvents
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
package import Errors
internal import Foundation
internal import Processes
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [QUIT]

    package enum QuitMode: String, Decodable, Sendable {
        case asking
        case saving
        case discarding
        case forcing

        var saveOptions: OSType? {
            switch self {
                case .saving: OSType(kAEYes)
                case .discarding: OSType(kAENo)
                case .asking: OSType(kAEAsk)
                case .forcing: nil
            }
        }
    }

    private enum QuitProgress {
        case waiting
        case waitingWithPrompt
        case requested
        case requestedWithPrompt

        func observing(_ change: InstanceEvent.Change?) -> Self {
            switch (self, change?.is(\.prompting) == true) {
                case (.waiting, true): .waitingWithPrompt
                case (.requested, true): .requestedWithPrompt
                case (.waiting, false), (.waitingWithPrompt, _), (.requested, false), (.requestedWithPrompt, _): self
            }
        }
    }

    private nonisolated func quit(_ mode: QuitMode, in dictionary: ScriptingDictionary?) async throws(DomainError<AutomationReason>) -> InstanceState {
        let subject = "quit of \(instance.displayName)"
        let saves = { (eventClass: AEEventClass, eventID: AEEventID) -> Bool in
            dictionary?.commands.contains { command in
                command.eventClass == eventClass && command.eventID == eventID && command.parameters.contains { parameter in parameter.code == AEKeyword(keyAESaveOptions) }
            } == true
        }
        let (quitting, closing): (OSType?, OSType?) =
            switch (mode, saves(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)), saves(AEEventClass(kAECoreSuite), AEEventID(kAEClose))) {
                case (.forcing, _, _), (.asking, false, _), (_, false, false): (nil, nil)
                case (_, true, _): (mode.saveOptions, nil)
                case (.saving, false, true), (.discarding, false, true): (nil, mode.saveOptions)
            }
        let (readiness, ready) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { ready.finish() }
        let refusals = readiness.prefix(1).compactMap { [instance] () async -> DomainError<AutomationReason>? in
            let event = { (eventClass: AEEventClass, eventID: AEEventID, parameters: [AEKeyword: NSAppleEventDescriptor]) -> NSAppleEventDescriptor in
                let built = NSAppleEventDescriptor(
                    eventClass: eventClass,
                    eventID: eventID,
                    targetDescriptor: NSAppleEventDescriptor(processIdentifier: instance.process.pid),
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID),
                )
                for (keyword, value) in parameters { built.setParam(value, forKeyword: keyword) }
                return built
            }
            let closed: Result<Void, DomainError<AppleEventReason>>? =
                if let closing, let every = AppleEventValue.Ordinal.every.specifier(DescType(cDocument)) {
                    await Result { () async throws(DomainError<AppleEventReason>) in
                        let parameters: [AEKeyword: NSAppleEventDescriptor] = [
                            AEKeyword(keyDirectObject): every,
                            AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: closing),
                        ]
                        try await NSAppleEventDescriptor.send(event(AEEventClass(kAECoreSuite), AEEventID(kAEClose), parameters)) { _ in }
                    }
                } else {
                    nil
                }
            let asked: Result<Void, DomainError<AppleEventReason>>? =
                switch (mode, closed) {
                    case (.forcing, _): nil
                    case (_, .failure(let error)) where error.reason[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
                    case (_, _):
                        await Result { () async throws(DomainError<AppleEventReason>) in
                            let parameters: [AEKeyword: NSAppleEventDescriptor] = quitting.map { saving in [AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: saving)] } ?? [:]
                            try await NSAppleEventDescriptor.send(event(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), parameters)) { _ in }
                        }
                }
            let signal: Result<Int32?, DomainError<AutomationReason>> =
                switch asked {
                    case nil: .success(SIGKILL)
                    case .success: .success(nil)
                    case .failure where instance.process.hasExited: .success(nil)
                    case .failure(let error) where error.reason == .undelivered(AppleEventStatus(OSStatus(procNotFound))): .success(SIGTERM)
                    case .failure(let error) where mode == .asking && error.reason.is(\.notPermitted):
                        instance.application.terminate() ? .success(nil) : .failure(DomainError<AutomationReason>(subject: subject, reason: .event(error)))
                    case .failure(let error): .failure(DomainError<AutomationReason>(subject: subject, reason: .event(error)))
                }
            switch signal {
                case .failure(let error): return error
                case .success(nil): return nil
                case .success(let chosen?):
                    do throws(DomainError<ProcessReason>) {
                        try instance.process.signal(chosen)
                    } catch  where error.reason == .system(.noSuchProcess) {
                        return nil
                    } catch {
                        return DomainError<AutomationReason>(subject: subject, reason: .process(error))
                    }
                    return nil
            }
        }
        let outcome: Result<InstanceState, DomainError<AutomationReason>> = await Result { () async throws(DomainError<AutomationReason>) -> InstanceState in
            var progress = QuitProgress.waiting
            for await element in merge(
                chain(await messages().map { message -> Result<Message, DomainError<AutomationReason>>? in .success(message) }, [Result<Message, DomainError<AutomationReason>>?.none].async),
                refusals.map { refusal -> Result<Message, DomainError<AutomationReason>>? in .failure(refusal) },
            ) {
                guard let message = try element?.get() else { break }
                progress = progress.observing(message[case: \.event]?.change)
                guard let state = message[case: \.state] else { continue }
                switch (state, mode, progress) {
                    case (.exited(let termination), _, _):
                        if termination.report != nil || termination.exit.producesReport == false { return state }
                        var latest: InstanceState = state
                        for await next in await states() {
                            latest = next
                            guard case .exited(let finalTermination) = next else { break }
                            if finalTermination.report != nil { return next }
                        }
                        return latest
                    case (.failed(let error), _, _):
                        throw error
                    case (.running(let activity), let mode, .requested) where mode != .forcing && activity.prompting.isEmpty:
                        return state
                    case (_, _, .waiting), (_, _, .waitingWithPrompt):
                        progress =
                            switch progress {
                                case .waiting, .requested: .requested
                                case .waitingWithPrompt, .requestedWithPrompt: .requestedWithPrompt
                            }
                        await mark(quitSent: true)
                        ready.yield()
                    case (_, _, .requested), (_, _, .requestedWithPrompt):
                        continue
                }
            }
            return await update()
        }
        await mark(quitSent: false)
        return try outcome.get()
    }

    package nonisolated func quit(
        _ mode: QuitMode,
        dictionaries: ScriptingDictionaries,
    ) async throws(DomainError<AutomationReason>) -> (state: InstanceState, released: DomainError<AutomationReason>?) {
        let installation: Installation? =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in
                try [.saving, .discarding].contains(mode) ? instance.bundleURL.map { url throws(DomainError<ApplicationReason>) in try Installation(at: url) } : nil
            }) {
                case .success(let found): found
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        let scriptable: Bool =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in try installation?.scriptable ?? false }) {
                case .success(let flag): flag
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        let dictionary: ScriptingDictionary? = if let installation, scriptable { try await dictionaries.dictionary(of: installation) } else { nil }
        let pid = instance.process.pid
        let hold = try await foregroundGrant.holding(
            excluding: { application in application.processIdentifier == pid },
            { () async throws(DomainError<AutomationReason>) in try await quit(mode, in: dictionary) },
        )
        return (try hold.value.get(), hold.released)
    }
}
