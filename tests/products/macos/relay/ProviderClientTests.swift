internal import AsyncAlgorithms
internal import CasePathsCore
internal import Foundation
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

private let toolWithWorker = """
    #!/bin/sh
    sh -c 'trap ": > ended; exit" TERM; : > started; i=0; while [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done' &
    wait
    """

private func appears(_ file: URL) async -> Bool {
    await AsyncTimerSequence(interval: .milliseconds(20), clock: .continuous).prefix(200).contains { _ in FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ProviderClientTests {
    @Test func canceledReadEndsTheToolAndTheProcessesItStarted() async throws {
        let home = try TemporaryFolder.current.url
        let locations = FileLocations(state: home, environment: ["HOME": home.path(percentEncoded: false), "XDG_STATE_HOME": home.path(percentEncoded: false)])
        let tool = home.appending(path: "colab-tool/colab")
        try await tool.write(Data(toolWithWorker.utf8), permissions: .ownerReadWriteExecute)
        try await locations.colabActiveFile.write(Data(#"{"type":"authorized_user","account":"ada","refresh_token":"token"}"#.utf8))
        let client = ColabClient(locations: locations, environment: ["PATH": "\(tool.deletingLastPathComponent().path(percentEncoded: false)):/bin:/usr/bin"])
        let account = Account(id: UUID(), provider: .colab, identity: try AccountIdentity(accountID: "ada", organizationID: nil, email: nil, plan: nil))

        let read = try await client.usage(of: account, in: .active)
        let reading = Task { await Result { () async throws(AccountError) in try await read().1 } }
        #expect(await appears(home.appending(path: "started")))
        reading.cancel()
        #expect(await reading.value[case: \.failure]?.isCancellation == true)
        #expect(await appears(home.appending(path: "ended")))
    }
}
