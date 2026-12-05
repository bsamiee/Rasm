import AppKit
import AppleEvents
import Applications
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import Foundation
import Processes
import System

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    package enum QuitMode: String, Decodable, Sendable {
        case asking
        case saving
        case discarding
        case forcing

        var saveOptions: OSType? {
            switch self {
                case .asking: kAEAsk
                case .saving: kAEYes
                case .discarding: kAENo
                case .forcing: nil
            }
        }
    }

    private nonisolated func quit(
        _ mode: QuitMode,
        in dictionary: ScriptingDictionary?,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(ApplicationFailure) -> InstanceState {
        let subject = "quit of \(instance.application.name)"
        let deadline: Duration = .seconds(120)
        let ends = clock.now.advanced(by: deadline)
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
        let refusals = readiness.prefix(1).compactMap { [instance] () async -> ApplicationFailure? in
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
            let closed: Result<Void, AppleEventFailure>? =
                if let closing, let every = AppleEventValue.Ordinal.every.specifier(DescType(cDocument)) {
                    await Result { () async throws(AppleEventFailure) in
                        let parameters: [AEKeyword: NSAppleEventDescriptor] = [AEKeyword(keyDirectObject): every, AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: closing)]
                        try await NSAppleEventDescriptor.send(event(AEEventClass(kAECoreSuite), AEEventID(kAEClose), parameters), within: deadline) { _ in }
                    }
                } else {
                    nil
                }
            let asked: Result<Void, AppleEventFailure>? =
                switch (mode, closed) {
                    case (.forcing, _): nil
                    case (_, .failure(let error)) where error.reason[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
                    case (_, _):
                        await Result { () async throws(AppleEventFailure) in
                            let parameters: [AEKeyword: NSAppleEventDescriptor] = quitting.map { saving in [AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: saving)] } ?? [:]
                            try await NSAppleEventDescriptor.send(event(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), parameters), within: deadline) { _ in }
                        }
                }
            let signal: Result<Int32?, ApplicationFailure> =
                switch asked {
                    case nil: .success(SIGKILL)
                    case .success: .success(nil)
                    case .failure where instance.process.hasExited: .success(nil)
                    case .failure(let error) where error.reason == .undelivered(AppleEventFailure.Status(OSStatus(procNotFound))): .success(SIGTERM)
                    case .failure(let error) where mode == .asking && error.reason.is(\.notPermitted):
                        instance.application.terminate() ? .success(nil) : .failure(ApplicationFailure(subject: subject, reason: .event(error)))
                    case .failure(let error): .failure(ApplicationFailure(subject: subject, reason: .event(error)))
                }
            switch signal {
                case .failure(let error): return error
                case .success(nil): return nil
                case .success(let chosen?):
                    do throws(ProcessFailure) { try instance.process.signal(chosen) } catch  where error.reason == .system(.noSuchProcess) {} catch {
                        return ApplicationFailure(subject: subject, reason: .process(error))
                    }
                    return nil
            }
        }
        let outcome: Result<InstanceState, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> InstanceState in
            var sent: Bool = false
            var prompted: Bool = false
            for await element in merge(
                chain(await messages().map { message -> Result<Message, ApplicationFailure>? in .success(message) }, [Result<Message, ApplicationFailure>?.none].async),
                refusals.map { refusal -> Result<Message, ApplicationFailure>? in .failure(refusal) },
                AsyncTimerSequence(interval: deadline, clock: clock).prefix(1).map { _ in Result<Message, ApplicationFailure>?.none },
            ) {
                guard let message = try element?.get() else { break }
                prompted = prompted || message[case: \.event]?.change.is(\.prompting) == true
                guard let state = message[case: \.state] else { continue }
                switch (state, mode == .forcing, sent) {
                    case (.exited(let termination), _, _):
                        if termination.report != nil || termination.exit.producesReport == false { return state }
                        let remaining: Duration = clock.now.duration(to: ends)
                        guard remaining > .zero else { return state }
                        let drained: InstanceState? = await Task.withTimeout(remaining, clock: clock) {
                            var latest: InstanceState = state
                            for await next in await self.states() {
                                latest = next
                                if let ended = next[case: \.exited], ended.report != nil || ended.exit.producesReport == false { return latest }
                            }
                            return latest
                        }
                        return drained ?? state
                    case (.running(let running), false, _) where prompted || !running.prompting.isEmpty || running.status.is(\.unresponsive) && running.status.isIdle: return state
                    case (.running(let running), false, false) where running.status.is(\.unresponsive) && !running.status.isIdle && running.status != .unresponsive(thread: .runnable): continue
                    case (_, _, false):
                        sent = true
                        ready.yield()
                        ready.finish()
                        await mark(quitSent: true)
                    case (_, _, true): continue
                }
            }
            return await current
        }
        await mark(quitSent: false)
        return try outcome.get()
    }

    package nonisolated func quit(
        _ mode: QuitMode,
        dictionaries: ScriptingDictionaries,
    ) async throws(ApplicationFailure) -> (state: InstanceState, released: ApplicationFailure?) {
        let installation: Installation?
        do throws(ApplicationsFailure) {
            installation = try [.saving, .discarding].contains(mode) ? instance.application.bundleURL.map { url throws(ApplicationsFailure) in try Installation(at: url) } : nil
        } catch {
            throw ApplicationFailure(error)
        }
        let scriptable: Bool
        do throws(ApplicationsFailure) {
            scriptable = try installation?.scriptable ?? false
        } catch {
            throw ApplicationFailure(error)
        }
        let dictionary: ScriptingDictionary? = if let installation, scriptable { try await dictionaries.dictionary(of: installation) } else { nil }
        let pid = instance.process.pid
        let hold = try await ForegroundGrant.shared.holding(
            excluding: { application in application.processIdentifier == pid },
            { () async throws(ApplicationFailure) in try await quit(mode, in: dictionary) },
        )
        return (try hold.value.get(), hold.released)
    }
}
