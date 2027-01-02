internal import CustomDump
internal import Processes
internal import System
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let (app, helper, daemon, foreign) = (ProcessInstance(pid: 41, started: 1), ProcessInstance(pid: 42, started: 1), ProcessInstance(pid: 43, started: 1), ProcessInstance(pid: 44, started: 1))

// --- [TESTS] ---------------------------------------------------------------------------

struct ApplicationProcessesTests {
    @Test(
        arguments: [
            ("/Applications/Editor.app/Contents/Library/LoginItems/Helper.app/Contents/MacOS/Helper", true), ("/Applications/Editor.app/Contents/PlugIns/Widget.appex/Contents/MacOS/Widget", false),
            ("/Applications/Editor.app/Contents/PlugIns/Widget.APPEX/Contents/MacOS/Widget", false), ("/Applications/Editor.appendix/Contents/MacOS/Editor", false)
        ] as [(FilePath, Bool)]) func aHelperBelongsToItsAppAndAnExtensionToItsHost(program: FilePath, isOwned: Bool)
    { #expect(ApplicationProcesses.contains(program, in: ["/Applications/Editor.app"]) == isOwned) }

    @Test func processesAreKeptApartByWhoRunsThem() {
        let processes = ApplicationProcesses([app: (true, 501), helper: (false, 501), daemon: (false, 0), foreign: (true, 502)], user: 501)
        expectNoDifference(processes.applications, [app])
        expectNoDifference(processes.helpers, [helper])
        expectNoDifference(processes.system, [daemon])
        expectNoDifference(processes.others, [foreign])
        expectNoDifference(processes.own, [app, helper])
        expectNoDifference(processes.all, [app, helper, daemon, foreign])
    }

    @Test func aMachineServiceIsNeverAnApplicationQuitTargetEvenForRoot() {
        let processes = ApplicationProcesses([daemon: (true, 0), helper: (false, 0)], user: 0)
        expectNoDifference(processes.system, [daemon, helper])
        #expect(processes.own.isEmpty)
    }

    @Test func eachProcessKeepsOneRoleWhenItsOwnerChangesBetweenReadings() {
        let first = ApplicationProcesses([app: (true, 501), helper: (false, 0)], user: 501)
        let next = ApplicationProcesses([app: (false, 0), helper: (false, 502)], user: 501)
        let result = first.union(next)
        expectNoDifference(result.applications, [])
        expectNoDifference(result.system, [app])
        expectNoDifference(result.others, [helper])
        expectNoDifference(result.own, [])
    }

    @Test func aHelperWithABundleOfItsOwnCountsAsTheAppItIs() {
        let (suite, agent) = (ApplicationProcesses([app: (true, 501), helper: (false, 501)], user: 501), ApplicationProcesses([helper: (true, 501)], user: 501))
        expectNoDifference([suite.union(agent), agent.union(suite)].map(\.applications), [[app, helper], [app, helper]])
        #expect(suite.union(agent).helpers.isEmpty)
    }
}
