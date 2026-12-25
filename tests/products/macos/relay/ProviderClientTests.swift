internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

private let toolWithWorker = """
    #!/bin/sh
    sh -c 'trap "" TERM; i=0; while [ $i -lt 400 ]; do : > alive; sleep 0.02; i=$((i + 1)); done' &
    wait
    """

private func appears(_ file: URL, within checks: Int = 200) async -> Bool {
    await AsyncTimerSequence(interval: .milliseconds(20), clock: .continuous).prefix(checks).contains { _ in FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }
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
        let trace = home.appending(path: "alive")
        #expect(await appears(trace))
        reading.cancel()
        #expect(await reading.value[case: \.failure]?.isCancellation == true)
        try FileManager.default.removeItem(at: trace)
        #expect(await !appears(trace, within: 25))
    }

    @Test func damagedActiveCodexLoginLeavesOtherAccountsWritable() async throws {
        let home = try TemporaryFolder.current.url
        let locations = FileLocations(state: home, environment: ["HOME": home.path(percentEncoded: false)])
        let claims = Data(#"{"email":"ada","https://api.openai.com/auth":{"chatgpt_user_id":"ada"}}"#.utf8).base64EncodedString().replacing("=", with: "")
        let (signedIn, saved) = (UUID(), UUID())
        try await CodexLogin.file(in: locations.codexHome(signedIn)).write(Data(#"{"auth_mode":"chatgpt","tokens":{"id_token":"a.\#(claims).c","account_id":"org"}}"#.utf8))
        try await CodexLogin.file(in: home.appending(path: ".codex")).write(Data(#"{"auth_mode":"chatgpt","tokens":{"account_id":"org"}}"#.utf8))
        let login = try #require(try CodexLogin.stored(in: locations.codexHome(signedIn)).login)
        try await CodexClient(locations: locations, environment: [:]).write(login, to: .saved(saved))
        expectNoDifference(try CodexLogin.stored(in: locations.codexHome(saved)).login?.identity.accountID, "ada")
    }
}
