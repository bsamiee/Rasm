internal import Carbon.OpenScripting
internal import Concurrency
internal import CoreServices.AE
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Privacy
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Interruption { case expired, replaced }

private func reply(_ parameters: [(Int, NSAppleEventDescriptor)]) -> NSAppleEventDescriptor {
    let reply = NSAppleEventDescriptor.record()
    parameters.forEach { keyword, value in reply.setParam(value, forKeyword: AEKeyword(keyword)) }
    return reply
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AppleEventTests {

    // --- [DISPATCH]

    @Test(arguments: [(Interruption.expired, ApplicationError.deadlineExpired), (.replaced, .notRunning)]) private func anEventInterruptedWhileItIsBuiltIsNeverSent(
        interruption: Interruption, expected: ApplicationError
    ) async {
        let clock = HeldClock.stopped
        let isLive = Atomic(true)
        _ = await confirmation(expectedCount: 0) { sent in
            await #expect(throws: expected) {
                try await EventDispatch.perform(
                    by: clock.now.advanced(by: .seconds(5)), clock: clock,
                    requiringLive: { () throws(ApplicationError) in try ApplicationError.require(isLive.load(ordering: .acquiring), .notRunning) },
                    making: {
                        switch interruption {
                        case .expired: clock.advance(by: .seconds(5))
                        case .replaced: isLive.store(false, ordering: .releasing)
                        }
                        return .null()
                    }
                ) { _, _ in sent() }
            }
        }
    }

    @Test func aCancelledEventCannotLeaveItsQueue() throws {
        var dispatch = EventDispatch.queued
        dispatch.abandon()
        #expect(throws: ApplicationError.cancelled) { try dispatch.admit(by: nil, clock: ContinuousClock()) }
        var admitted = EventDispatch.queued
        expectNoDifference(try admitted.admit(by: nil, clock: ContinuousClock()), NSAppleEventTimeOutDefault)
        admitted.abandon()
        #expect(admitted == .admitted)
    }

    @Test(arguments: [(true, errAEWaitCanceled), (false, errAETimeout)]) func aSentEventReportsHowItsWaitEnded(isCancelled: Bool, status: Int) async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
        let (sent, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        defer { release.resolve() }
        let sending = Task {
            try await EventDispatch.perform(
                by: clock.now.advanced(by: .seconds(5)), clock: clock, requiringLive: {}, making: { .null() },
                interrupted: { isCancelled in .unanswered(AppleEventStatus(OSStatus(isCancelled ? errAEWaitCanceled : errAETimeout))) }
            ) { _, _ in
                sent.resolve()
                _ = release.wait()
            }
        }
        let timer = try #require(await pauses.first { _ in true })
        try await sent.value()
        isCancelled ? sending.cancel() : timer.answer()
        await #expect(throws: ApplicationError.unanswered(AppleEventStatus(OSStatus(status)))) { try await sending.value }
    }

    // --- [REPLIES]

    @Test func aReplyIsReadUnlessItReportsAnError() throws {
        let answer = (Int(keyDirectObject), NSAppleEventDescriptor(string: "done"))
        let replies = [reply([answer]), reply([answer, (Int(keyErrorNumber), NSAppleEventDescriptor(int32: noErr))])]
        expectNoDifference(try replies.map { reply in try reply.answer { value in value.stringValue } }, ["done", "done"])
        #expect(throws: ApplicationError.invalidReply) { try reply([answer, (Int(keyErrorNumber), NSAppleEventDescriptor(string: "nan"))]).answer { _ in () } }
        let refused = reply([
            answer, (Int(keyErrorNumber), NSAppleEventDescriptor(int32: OSStatus(errAEEventNotHandled))), (Int(keyErrorString), NSAppleEventDescriptor(string: "refused")),
            (Int(kOSAErrorOffendingObject), NSAppleEventDescriptor(string: "target"))
        ])
        #expect(throws: ApplicationError.replied(AppleEventStatus(OSStatus(errAEEventNotHandled)), message: "refused", offending: "target")) {
            try refused.answer(formatOffending: { value in value.stringValue }, reading: { _ in () })
        }
    }

    // --- [CONSENT]

    @Test func eachInquiryKeepsARefusalApartFromAQuestionNotYetAsked() throws {
        try Permission.Status(automation: noErr).requireAutomation()
        let refusals = [errAEEventNotPermitted, errAEEventWouldRequireUserConsent].map { status in OSStatus(status) }
        try refusals.forEach { status in
            let answer = try Permission.Status(automation: status)
            #expect(throws: ApplicationError.notPermitted(AppleEventStatus(status))) { try answer.requireAutomation() }
        }
        #expect(throws: ApplicationError.undelivered(AppleEventStatus(OSStatus(procNotFound)))) { try Permission.Status(automation: OSStatus(procNotFound)) }
        #expect(throws: ApplicationError.system(.notSupported)) { try Permission.Status.unavailable.requireAutomation() }
        #expect(throws: ApplicationError.notPermitted(AppleEventStatus(OSStatus(errAEEventNotPermitted)))) { try Permission.Status.restricted.requireAutomation() }
    }
}
