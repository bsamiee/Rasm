package import AppKit
package import AppleEvents
import AsyncAlgorithms
import CasePathsCore
import Foundation
package import Processes
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct Instance: Hashable, Sendable {
    package let application: NSRunningApplication
    package let process: ProcessInstance
}

extension Instance {
    package init(_ application: NSRunningApplication) throws(ApplicationFailure) {
        guard !application.isTerminated else { throw ApplicationFailure(subject: application.name, reason: .system(.noSuchProcess)) }
        do throws(Errno) { process = try ProcessInstance(of: application.processIdentifier) } catch { throw ApplicationFailure(subject: application.name, reason: .system(error)) }
        self.application = application
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension InstanceObserver {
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

    package nonisolated func quit(
        _ mode: QuitMode,
        within deadline: Duration = NSAppleEventDescriptor.replyDeadline,
        in dictionary: ScriptingDictionary? = nil,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(ApplicationFailure) -> InstanceState {
        let subject = "Quit of \(instance.application.name)"
        let saves = { (eventClass: AEEventClass, eventID: AEEventID) -> Bool in
            dictionary?.commands.contains { (command: ScriptingDictionary.Command) -> Bool in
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
        let refusals = readiness.prefix(1).compactMap { [instance] () async -> ApplicationFailure? in
            let event = { (eventClass: AEEventClass, eventID: AEEventID, parameters: [AEKeyword: NSAppleEventDescriptor]) -> NSAppleEventDescriptor in
                let target = NSAppleEventDescriptor(processIdentifier: instance.process.pid)
                let built = NSAppleEventDescriptor(
                    eventClass: eventClass,
                    eventID: eventID,
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID),
                )
                for (keyword, value) in parameters { built.setParam(value, forKeyword: keyword) }
                return built
            }
            let signal: Int32
            if mode == .forcing {
                signal = SIGKILL
            } else {
                do throws(AppleEventFailure) {
                    if let closing, let every = Ordinal.every.specifier(DescType(cDocument)) {
                        let closed = event(
                            AEEventClass(kAECoreSuite),
                            AEEventID(kAEClose),
                            [AEKeyword(keyDirectObject): every, AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: closing)],
                        )
                        do throws(AppleEventFailure) {
                            try await NSAppleEventDescriptor.send(closed, within: deadline) { _ in }
                        } catch {
                            guard case .replied(let status, _, _) = error.reason, status.code == OSStatus(errAENoSuchObject) else { throw error }
                        }
                    }
                    let quit = event(
                        AEEventClass(kCoreEventClass),
                        AEEventID(kAEQuitApplication),
                        quitting.map { saving in [AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: saving)] } ?? [:],
                    )
                    try await NSAppleEventDescriptor.send(quit, within: deadline) { _ in }
                    return nil
                } catch  where instance.process.hasExited {
                    return nil
                } catch  where error.reason == .undelivered(AppleEventFailure.Status(OSStatus(procNotFound))) {
                    signal = SIGTERM
                } catch {
                    return ApplicationFailure(subject: subject, reason: .event(error))
                }
            }
            do throws(Errno) {
                try instance.process.signal(signal)
                return nil
            } catch Errno.noSuchProcess {
                return nil
            } catch {
                return ApplicationFailure(subject: subject, reason: .system(error))
            }
        }
        var (sent, asked) = (false, false)
        for await element in merge(
            await messages().map { message -> Result<Message, ApplicationFailure>? in .success(message) },
            refusals.map { refusal -> Result<Message, ApplicationFailure>? in .failure(refusal) },
            AsyncTimerSequence(interval: deadline, clock: clock).prefix(1).map { _ in Result<Message, ApplicationFailure>?.none },
        ) {
            guard let message = try element?.get() else { break }
            asked = asked || message[case: \.event]?.change.is(\.asking) == true
            guard let state = message[case: \.state] else { continue }
            switch (state, mode == .forcing, sent) {
                case (.exited, _, _): return await states().reduce(state) { _, next in next }
                case (.running(let running), false, _) where asked || !running.asking.isEmpty || running.status.is(\.unresponsive) && running.status.isIdle: return state
                case (.running(let running), false, false) where running.status.is(\.unresponsive) && !running.status.isIdle && running.status != .unresponsive(thread: .runnable): continue
                case (_, _, false):
                    sent = true
                    ready.yield()
                case (_, _, true): continue
            }
        }
        return await current
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRunningApplication {
    package var name: String { localizedName ?? bundleIdentifier ?? "the application" }
}

extension NSWorkspace {
    func instances(of matching: (NSRunningApplication) -> Bool) throws(ApplicationFailure) -> [Instance] {
        try runningApplications
            .map { application throws(ApplicationFailure) -> Instance? in
                guard matching(application) else { return nil }
                do throws(ApplicationFailure) {
                    return try Instance(application)
                } catch  where error.reason == .system(.noSuchProcess) {
                    return nil
                }
            }
            .compactMap(\.self)
    }
}
