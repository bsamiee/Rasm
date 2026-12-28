import CustomDump
import Encoding
import Foundation
import Processes
import Synchronization
import TestSupport
import Testing

@testable import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let process = ProcessInstance(rawValue: "640@1700000000")

private let launches: [(prohibited: Bool, running: Bool, creating: Bool, configured: Bool, outcome: Result<Bool, ApplicationError>)] = [
    (true, true, true, false, .failure(process.map(ApplicationError.multipleInstancesProhibited) ?? .absent)), (true, false, true, false, .success(false)), (true, true, false, false, .success(true)),
    (false, true, true, true, .success(false)), (false, true, false, true, .failure(.alreadyRunning))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct InstallationLaunchTests {
    @Test func countsAnApplicationThatIsStillStartingAsRunning() throws {
        let resolve = { (name: String) in name == "Running" ? name : nil }
        let running = try Installation.applications(listed: ["Other", "Ended"], starting: { ["Starting"] }, resolving: resolve)
        expectNoDifference(running, ["Starting"])
        let listed = try Installation.applications(listed: ["Ended", "Running"], starting: { () throws(ApplicationError) in throw .refused }, resolving: resolve)
        expectNoDifference(listed, ["Running"])
    }

    @Test func leavesALaunchBeforeItAnswers() async throws {
        let callback = Mutex<(@Sendable (Int?, (any Error)?) -> Void)?>(nil)
        let left = Mutex(false)
        let executor = ManualExecutor()
        let launch = Task(executorPreference: executor) {
            defer { left.withLock { left in left = true } }
            return try await Installation.opened { answer in callback.withLock { $0 = answer } }
        }
        executor.runUntilIdle()
        launch.cancel()
        executor.runUntilIdle()
        let leftFirst = left.withLock(\.self)
        let submitted = callback.withLock(\.self)
        executor.release()
        let answer = try #require(submitted)
        answer(1, nil)
        let refusal = await #expect(throws: ApplicationError.self) { try await launch.value }
        #expect(leftFirst && refusal == .cancelled)
    }

    @Test(.temporaryFolder, arguments: launches) func startsNoSecondInstanceOfAnApplicationThatProhibitsIt(
        prohibited: Bool, running: Bool, creating: Bool, configured: Bool, outcome: Result<Bool, ApplicationError>
    ) throws {
        let bundle = try TemporaryFolder.current.url.appending(component: "Single.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle.appending(component: "Contents"), withIntermediateDirectories: true)
        let information: [String: JSONValue] = ["CFBundleIdentifier": .string("com.example.single"), "LSMultipleInstancesProhibited": .bool(prohibited)]
        try PropertyListEncoder().encode(information).write(to: bundle.appending(components: "Contents", "Info.plist"))
        let instances = try running ? [#require(process)] : []
        let reused = Result { () throws(ApplicationError) in try Installation(at: bundle).reusesInstance(of: instances, creating: creating, configured: configured) }
        #expect(reused == outcome)
    }
}
