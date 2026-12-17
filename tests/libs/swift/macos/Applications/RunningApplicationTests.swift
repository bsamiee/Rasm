internal import AppKit
internal import Applications
internal import CustomDump
internal import Foundation
internal import Processes
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RunningApplicationTests {
    @Test func rejectsDepartedAndStaleInstancesAsNotRunningAndRefusesProhibitedActivation() async throws {
        let running = try #require(RunningApplication.all().first)
        expectNoDifference(try RunningApplication(running.process), running)
        #expect(running.isAlive)

        let decoder = JSONDecoder()
        let departed = try decoder.decode(type(of: running.process), from: Data(#""\#(Int32.max)@1""#.utf8))
        let departedError = try #require(throws: ApplicationError.self) { _ = try RunningApplication(departed) }
        expectNoDifference(departedError.reason, .notRunning)

        let stale = try decoder.decode(type(of: running.process), from: Data(#""\#(running.process.pid)@\#(running.process.started + 1)""#.utf8))
        let staleError = try #require(throws: ApplicationError.self) { _ = try RunningApplication(stale) }
        expectNoDifference(staleError.reason, .notRunning)

        let prohibited = try #require(RunningApplication.all { application in application.activationPolicy == .prohibited }.first)
        let activationError = try await #require(throws: ApplicationError.self) { try await prohibited.activate() }
        expectNoDifference(activationError.reason, .refused)
    }
}
