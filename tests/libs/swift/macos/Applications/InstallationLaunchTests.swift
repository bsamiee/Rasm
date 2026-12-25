import Foundation
import Processes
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
        let running = try Installation.applications(listed: ["Other"], starting: { ["Other", "Starting"] }, matching: { name in name == "Starting" })
        #expect(running == ["Starting"])
    }

    @Test(.temporaryFolder, arguments: launches) func startsNoSecondInstanceOfAnApplicationThatProhibitsIt(
        prohibited: Bool, running: Bool, creating: Bool, configured: Bool, outcome: Result<Bool, ApplicationError>
    ) throws {
        let bundle = try TemporaryFolder.current.url.appending(component: "Single.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle.appending(component: "Contents"), withIntermediateDirectories: true)
        let information: [String: Any] = ["CFBundleIdentifier": "com.example.single", "LSMultipleInstancesProhibited": prohibited]
        try PropertyListSerialization.data(fromPropertyList: information, format: .xml, options: 0).write(to: bundle.appending(components: "Contents", "Info.plist"))
        let instances = try running ? [#require(process)] : []
        let reused = Result { () throws(ApplicationError) in try Installation(at: bundle).reusesInstance(of: instances, creating: creating, configured: configured) }
        #expect(reused == outcome)
    }
}
