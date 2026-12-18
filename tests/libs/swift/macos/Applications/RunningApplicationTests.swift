internal import AppKit
internal import CustomDump
internal import Processes
internal import Testing

@testable internal import Applications

// --- [CONSTANTS] -----------------------------------------------------------------------

private let lookups: [(requested: String, running: String?, accepted: Bool)] = [("4242@1700", "4242@1700", true), ("4242@1701", "4242@1700", false), ("4242@1700", nil, false)]

// --- [TESTS] ---------------------------------------------------------------------------

struct RunningApplicationTests {
    @Test(arguments: lookups) func acceptsOnlyTheInstanceRunningAtItsPidSinceItsStart(requested: String, running: String?, accepted: Bool) throws {
        let process = try #require(ProcessInstance(rawValue: requested))
        let current = try running.map { raw in RunningApplication(application: .current, process: try #require(ProcessInstance(rawValue: raw))) }
        let found = Result { () throws(ApplicationError) in try RunningApplication(process) { pid throws(ApplicationError) in pid == process.pid ? current : nil } }
        expectNoDifference(found.map(\.process), accepted ? .success(process) : .failure(ApplicationError(.notRunning)))
    }
}
