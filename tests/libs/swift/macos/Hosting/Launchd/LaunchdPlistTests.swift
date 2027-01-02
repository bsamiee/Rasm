internal import CustomDump
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

struct LaunchdPlistTests {
    private func job(_ keys: String) throws -> LaunchdPlist {
        let file = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>example.agent</string>\#(keys)</dict></plist>"#
        return try PropertyListDecoder().decode(LaunchdPlist.self, from: Data(file.utf8))
    }

    @Test func windowServerUsesTheSystemDaemonDeclaration() throws {
        let job = try LaunchdJob.windowServer
        expectNoDifference(job.label, "com.apple.WindowServer")
        expectNoDifference(job.file.lastPathComponent, "com.apple.WindowServer.plist")
        expectNoDifference(job.executable.lastComponent?.string, "WindowServer")
    }

    @Test(.temporaryFolder) func aJobResolvesBundleProgramFromTheSuppliedRoot() throws {
        let root = try TemporaryFolder.current.url
        let file = root.appending(component: "example.plist")
        let bundle = root.appending(component: "Editor.app", directoryHint: .isDirectory)
        try PropertyListEncoder().encode(["Label": "example.agent", "BundleProgram": "Contents/MacOS/Agent"]).write(to: file)
        let job = try LaunchdJob(contentsOf: file, in: bundle)
        expectNoDifference(job.executable, FilePath(bundle.appending(components: "Contents", "MacOS", "Agent")))
    }

    @Test func readsAJobWhoseOtherKeysOnlyLaunchdUnderstands() throws {
        let job = try job(
            "<key>BundleProgram</key><string>Contents/MacOS/Agent</string><key>ProcessType</key><string>SystemStandard</string><key>KeepAlive</key><dict><key>Crashed</key><string>soon</string></dict>"
                + "<key>Sockets</key><dict><key>Listeners</key><dict><key>SockFamily</key><string>VSOCK</string></dict></dict>")
        expectNoDifference(job.resolveExecutable(in: URL(filePath: "/Applications/Editor.app")), "/Applications/Editor.app/Contents/MacOS/Agent")
    }

    @Test(arguments: [("", LaunchdPlist.ExitTimeout.inherited), ("<key>ExitTimeOut</key><integer>0</integer>", .unbounded), ("<key>ExitTimeOut</key><integer>20</integer>", .after(.seconds(20)))])
    func leavesAnAppTheTimeLaunchdGivesIt(keys: String, limit: LaunchdPlist.ExitTimeout) throws { expectNoDifference(try job(keys).exitTimeout, limit) }

    @Test(arguments: [
        ("<key>BundleProgram</key><string>../../Other.app/Agent</string>", nil), ("<key>BundleProgram</key><string>/usr/bin/true</string>", nil),
        ("<key>Program</key><string>/usr/bin/true</string>", "/usr/bin/true"), ("<key>Program</key><string>true</string>", nil),
        ("<key>Program</key><string>/bin/job</string><key>ProgramArguments</key><array><string>alias</string></array>", "/bin/job"),
        ("<key>ProgramArguments</key><array><string>agent</string><string>--serve</string></array>", "/bin/agent"), ("", nil)
    ]) func findsTheExecutableTheJobNamesWithoutLeavingItsBundle(keys: String, executable: FilePath?) throws {
        let found = try job(keys).resolveExecutable(in: URL(filePath: "/Applications/Editor.app")) { candidate in candidate == "/bin/agent" }
        expectNoDifference(found, executable)
    }

    @Test(.temporaryFolder) func installedJobsNameWhatTheyLaunchAndSkipWhatCannotBeRead() throws {
        let library = try TemporaryFolder.current.url
        func install(_ name: String, _ text: String, in folder: String) throws {
            let directory = library.appending(component: folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: directory.appending(component: name))
        }
        let job = { (label: String, program: String) in
            let arguments = "<key>ProgramArguments</key><array><string>\(program)</string></array>"
            return #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>\#(label)</string>\#(arguments)</dict></plist>"#
        }
        try install("vendor.plist", job("com.example.agent", "/Applications/Editor.app/Contents/MacOS/Agent"), in: "LaunchAgents")
        try install("broken.plist", "not a property list", in: "LaunchAgents")
        try install("updater.plist", job("com.example.updater", "/Library/Editor/Updater"), in: "LaunchDaemons")
        let folders = ["LaunchAgents", "LaunchDaemons", "Missing"].map { name in library.appending(component: name, directoryHint: .isDirectory) }
        let jobs = LaunchdJob.installed(in: folders)
        expectNoDifference(jobs.installed.map(\.label), ["com.example.agent", "com.example.updater"])
        expectNoDifference(jobs.failures.count, 1)
        let bundle: FilePath = "/Applications/Editor.app"
        let bundled = LaunchdJob.installed(in: folders) { program in program.starts(with: bundle) }
        expectNoDifference(bundled.installed.map(\.executable), ["/Applications/Editor.app/Contents/MacOS/Agent"])
    }
}
