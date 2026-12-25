internal import CustomDump
internal import Foundation
internal import System
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

struct LaunchdPlistTests {
    private func job(_ keys: String) throws -> LaunchdPlist {
        let file = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>example.agent</string>\#(keys)</dict></plist>"#
        return try PropertyListDecoder().decode(LaunchdPlist.self, from: Data(file.utf8))
    }

    @Test func readsAJobWhoseOtherKeysOnlyLaunchdUnderstands() throws {
        let job = try job(
            "<key>BundleProgram</key><string>Contents/MacOS/Agent</string><key>ProcessType</key><string>SystemStandard</string><key>KeepAlive</key><dict><key>Crashed</key><string>soon</string></dict>"
                + "<key>Sockets</key><dict><key>Listeners</key><dict><key>SockFamily</key><string>VSOCK</string></dict></dict>")
        expectNoDifference(job.resolveExecutable(in: URL(filePath: "/Applications/Editor.app")), "/Applications/Editor.app/Contents/MacOS/Agent")
    }

    @Test(arguments: [("", nil), ("<key>ExitTimeOut</key><integer>0</integer>", nil), ("<key>ExitTimeOut</key><integer>20</integer>", Duration.seconds(20))]) func leavesAnAppTheTimeLaunchdGivesIt(
        keys: String, limit: Duration?
    ) throws { expectNoDifference(try job(keys).exitTimeout, limit) }

    @Test(arguments: [
        ("<key>BundleProgram</key><string>../../Other.app/Agent</string>", nil), ("<key>BundleProgram</key><string>/usr/bin/true</string>", nil),
        ("<key>Program</key><string>/usr/bin/true</string>", "/usr/bin/true"), ("<key>Program</key><string>true</string>", nil),
        ("<key>ProgramArguments</key><array><string>agent</string><string>--serve</string></array>", "/bin/agent"), ("", nil)
    ]) func findsTheExecutableTheJobNamesWithoutLeavingItsBundle(keys: String, executable: FilePath?) throws {
        let found = try job(keys).resolveExecutable(in: URL(filePath: "/Applications/Editor.app")) { candidate in candidate == "/bin/agent" }
        expectNoDifference(found, executable)
    }
}
