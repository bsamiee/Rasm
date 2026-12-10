import AppKit
import AppleEvents
import Applications
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import Errors
import Foundation
import Processes
import System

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

    private nonisolated func quit(_ mode: QuitMode, in dictionary: ScriptingDictionary?) async throws(AutomationError) -> InstanceState {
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
        let refusals = readiness.prefix(1).compactMap { [instance] () async -> AutomationError? in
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
            let closed: Result<Void, AppleEventError>? =
                if let closing, let every = AppleEventValue.Ordinal.every.specifier(DescType(cDocument)) {
                    await Result { () async throws(AppleEventError) in
                        let parameters: [AEKeyword: NSAppleEventDescriptor] = [
                            AEKeyword(keyDirectObject): every,
                            AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: closing),
                        ]
                        try await NSAppleEventDescriptor.send(event(AEEventClass(kAECoreSuite), AEEventID(kAEClose), parameters)) { _ in }
                    }
                } else {
                    nil
                }
            let asked: Result<Void, AppleEventError>? =
                switch (mode, closed) {
                    case (.forcing, _): nil
                    case (_, .failure(let error)) where error.reason[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
                    case (_, _):
                        await Result { () async throws(AppleEventError) in
                            let parameters: [AEKeyword: NSAppleEventDescriptor] = quitting.map { saving in [AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: saving)] } ?? [:]
                            try await NSAppleEventDescriptor.send(event(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), parameters)) { _ in }
                        }
                }
            let signal: Result<Int32?, AutomationError> =
                switch asked {
                    case nil: .success(SIGKILL)
                    case .success: .success(nil)
                    case .failure where instance.process.hasExited: .success(nil)
                    case .failure(let error) where error.reason == .undelivered(AppleEventError.Status(OSStatus(procNotFound))): .success(SIGTERM)
                    case .failure(let error) where mode == .asking && error.reason.is(\.notPermitted):
                        instance.application.terminate() ? .success(nil) : .failure(AutomationError(subject: subject, reason: .event(error)))
                    case .failure(let error): .failure(AutomationError(subject: subject, reason: .event(error)))
                }
            switch signal {
                case .failure(let error): return error
                case .success(nil): return nil
                case .success(let chosen?):
                    do throws(ProcessError) {
                        try instance.process.signal(chosen)
                    } catch  where error.reason == .system(.noSuchProcess) {
                        return nil
                    } catch {
                        return AutomationError(subject: subject, reason: .process(error))
                    }
                    return nil
            }
        }
        let outcome: Result<InstanceState, AutomationError> = await Result { () async throws(AutomationError) -> InstanceState in
            var sent = false
            var prompted = false
            for await element in merge(
                chain(await messages().map { message -> Result<Message, AutomationError>? in .success(message) }, [Result<Message, AutomationError>?.none].async),
                refusals.map { refusal -> Result<Message, AutomationError>? in .failure(refusal) },
            ) {
                guard let message = try element?.get() else { break }
                prompted = prompted || message[case: \.event]?.change.is(\.prompting) == true
                guard let state = message[case: \.state] else { continue }
                switch (state, mode == .forcing, sent) {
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
                    case (.running(let activity), false, true) where !prompted && activity.prompting.isEmpty:
                        return state
                    case (_, _, false):
                        sent = true
                        await mark(quitSent: true)
                        ready.yield()
                    case (_, _, true):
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
    ) async throws(AutomationError) -> (state: InstanceState, released: AutomationError?) {
        let installation: Installation? =
            switch Result(catching: { () throws(ApplicationError) in
                try [.saving, .discarding].contains(mode) ? instance.bundleURL.map { url throws(ApplicationError) in try Installation(at: url) } : nil
            }) {
                case .success(let found): found
                case .failure(let error): throw AutomationError(error)
            }
        let scriptable: Bool =
            switch Result(catching: { () throws(ApplicationError) in try installation?.scriptable ?? false }) {
                case .success(let flag): flag
                case .failure(let error): throw AutomationError(error)
            }
        let dictionary: ScriptingDictionary? = if let installation, scriptable { try await dictionaries.dictionary(of: installation) } else { nil }
        let pid = instance.process.pid
        let hold = try await ForegroundGrant.shared.holding(
            excluding: { application in application.processIdentifier == pid },
            { () async throws(AutomationError) in try await quit(mode, in: dictionary) },
        )
        return (try hold.value.get(), hold.released)
    }
}
