internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import JSONRPC
internal import Processes
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Tools {
    let home: URL
    let environment: [Subprocess.Environment.Key: String]
    let locations: FileLocations

    init() throws {
        home = try TemporaryFolder.current.url
        let folder = try home.localPath
        environment = ["HOME": folder.string, "XDG_STATE_HOME": folder.string, "CODEX_HOME": folder.appending(".codex").string, "PATH": folder.string]
        locations = FileLocations(state: home, environment: environment)
    }

    var ready: URL { home.appending(path: "ready") }
    var codex: CodexClient { CodexClient(locations: locations, environment: environment) { _ in Issue.record("Codex opened a page") } }

    func install(_ name: String, _ script: String) async throws {
        try await home.appending(path: name).write(Data("#!/bin/sh\nset -eu\n\(script)\n".utf8), permissions: .ownerReadWriteExecute)
    }

    func installPeer(_ name: String, answering replies: KeyValuePairs<String, String>) async throws {
        let arms = replies.map { method, reply in #"*'\#(method)'*) printf '\#(reply)\n' "$id" ;;"# }
        try await install(name, #"""
            while IFS= read -r frame; do
                printf '%s\n' "$frame" >> "$0.log"
                id=$(printf '%s' "$frame" | /usr/bin/plutil -extract id raw -n -- - || :)
                case "$frame" in
                    \#(arms.joined(separator: "\n"))
                    *'"initialize"'*) printf '{"id":"%s","result":{}}\n' "$id" ;;
                esac
            done
            """#)
    }

    func log(of name: String) throws -> [String] { try String(contentsOf: home.appending(path: "\(name).log"), encoding: .utf8).split(separator: "\n").map(String.init) }

    func codexLogin(_ id: UUID) async throws -> CodexLogin {
        let claims = Data(#"{"email":"ada","https://api.openai.com/auth":{"chatgpt_user_id":"ada"}}"#.utf8).base64EncodedString().replacing("=", with: "")
        try await CodexLogin.file(in: locations.codexHome(id)).write(Data(#"{"auth_mode":"chatgpt","tokens":{"id_token":"a.\#(claims).c","account_id":"org"}}"#.utf8))
        return try #require(try CodexLogin.stored(in: locations.codexHome(id)).held)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ProviderClientTests {

    // --- [TOOLS]

    @Test func canceledReadEndsTheToolAndTheProcessesItStarted() async throws {
        let tools = try Tools()
        let pipe = try tools.home.appending(path: "worker").localPath
        _ = try fileCall { unsafe pipe.withPlatformString { name in unsafe mkfifo(name, S_IRUSR | S_IWUSR) } }
        let reader = OwnedFileDescriptor(try FileDescriptor.open(pipe, .readOnly, options: [.nonBlocking, .closeOnExec]))
        defer { extendLifetime(reader) }
        try await tools.install("colab", #"""
            /bin/sh -c 'trap "" TERM; exec 3> "$HOME/worker"; printf W >&3; : > "$HOME/ready"; while :; do /bin/sleep 1; done' &
            wait
            """#)
        try await tools.locations.colabActiveFile.write(Data(#"{"type":"authorized_user","account":"ada","refresh_token":"token"}"#.utf8))
        let read = try await ColabClient(locations: tools.locations, environment: tools.environment).usage(of: .named("ada", with: .colab), in: .active)
        let reading = Task { await Result { () async throws(AccountError) in try await read().1 } }
        try await TemporaryFolder.waitForFile(at: tools.ready)
        reading.cancel()
        #expect(await reading.value[case: \.failure]?.isCancellation == true)
        let descriptor = reader.descriptor
        let written = try await Task.withDeadline(in: .seconds(10)) { try await descriptor.chunks().reduce(into: Data()) { bytes, chunk in bytes.append(chunk) } }
        expectNoDifference(written, Data("W".utf8))
    }

    private enum Exit: CaseIterable, Codable { case signedIn, refused, canceled, undeletable }

    @Test(arguments: Exit.allCases) private func colabSignInKeepsItsLoginAloneInAPrivateFolder(exit: Exit) async throws {
        let (tools, id) = (try Tools(), UUID())
        let file = tools.locations.colabFile(id)
        let login = #"{"type":"authorized_user","account":"ada@example.com","refresh_token":"synthetic"}"#
        let ending =
            switch exit {
            case .signedIn: "printf '%s' '\(login)' > \"$CLOUDSDK_CONFIG/application_default_credentials.json\""
            case .refused: "exit 23"
            case .canceled: "while :; do /bin/sleep 1; done"
            case .undeletable: "/bin/mkdir kept; : > kept/file; /bin/chmod 500 kept; exit 23"
            }
        try await tools.install("gcloud", "printf '%s\\n' \"$@\" > \"$0.log\"; : > \"$HOME/ready\"; \(ending)")
        let client = ColabClient(locations: tools.locations, environment: tools.environment)
        let identity = try Account.named("ada@example.com").identity
        let signIn = Task { await AccountError.failure { () async throws(AccountError) in try await client.authenticate(id: id, as: identity) } }
        let folder = file.deletingLastPathComponent()
        func left() throws -> [URL] { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        try await TemporaryFolder.waitForFile(at: tools.ready)
        (exit == .canceled ? signIn : nil)?.cancel()
        let failure = await signIn.value
        switch exit {
        case .signedIn:
            #expect(failure == nil)
            expectNoDifference(try Data(contentsOf: file), Data(login.utf8))
        case .refused: expectNoDifference(failure?[case: \.process]?[case: \.exit]?.1, .exited(23))
        case .canceled: #expect(failure?.isCancellation == true)
        case .undeletable:
            expectNoDifference(failure?.errors.first?[case: \.process]?[case: \.exit]?.1, .exited(23))
            #expect(failure?.errors.last?.is(\.file) == true)
            try left().forEach { staging in try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.appending(path: "kept").localPath.string) }
        }
        expectNoDifference(try tools.log(of: "gcloud").prefix(4), ["auth", "application-default", "login", "ada@example.com"])
        expectNoDifference(try left().map(\.lastPathComponent).filter { name in exit != .undeletable || !name.hasPrefix("gcloud-") }, exit == .signedIn ? ["adc.json"] : [])
        expectNoDifference(try FileManager.default.attributesOfItem(atPath: folder.localPath.string)[.posixPermissions] as? Int, 0o700)
    }

    @Test func leadingConnectionFailureOutranksItsCleanup() async throws {
        let tool = ProviderTool(.openAI, .name("codex"), environment: [:])
        func cause(_ failure: JSONRPCError) -> AccountError { tool.connectionFailure(.aggregate([failure, .closed])).cause }
        let missing = await #expect(throws: SubprocessError.self) { try await tool.executable.resolveExecutablePath(in: .custom([:])) }
        expectNoDifference(cause(.process(try #require(missing)))[case: \.notInstalled], .openAI)
        expectNoDifference(cause(.exited(.exited(1), standardError: "Your account is on hold https://example.invalid/appeal"))[case: \.accountOnHold]?.absoluteString, "https://example.invalid/appeal")
        #expect(cause(.refused(.init(code: .internalError, message: "refused"))).isInternalRefusal)
        #expect(cause(.cancelled).isCancellation)
    }

    @Test(arguments: [false, true]) func antigravitySignInSpeaksVersionedMessages(refused: Bool) async throws {
        let tools = try Tools()
        let reply = refused ? #""error":{"code":-32603,"message":"declined"}"# : #""result":{}"#
        try await tools.installPeer(
            "agy", answering: [#""initialize""#: #"{"jsonrpc":"2.0","id":"%s","result":{}}"#, "authenticate": #"{"jsonrpc":"2.0","id":"%s",\#(reply)}"#])
        let client = AntigravityClient(locations: tools.locations, environment: tools.environment)
        let refusal = await AccountError.failure { () async throws(AccountError) in try await client.authenticate(id: UUID(), as: nil) }
        expectNoDifference(refusal?.isInternalRefusal, refused ? true : nil)
        #expect(try tools.log(of: "agy").allSatisfy { frame in frame.contains(#""jsonrpc":"2.0""#) })
    }

    // --- [CODEX]

    @Test(arguments: [nil, Errno.permissionDenied]) func codexSignInTakesAnEarlyCompletionAndCancelsItsOwnLogin(refusal: Errno?) async throws {
        let tools = try Tools()
        let started = [
            #"{"method":"account/login/completed","params":{"loginId":"other","success":false,"error":"unrelated"}}"#,
            #"{"method":"account/login/completed","params":{"loginId":"ours","success":true}}"#, #"{"id":"%s","result":{"loginId":"ours","authUrl":"https://example.invalid/open"}}"#
        ]
        try await tools.installPeer("codex", answering: ["start": started.joined(separator: #"\n"#), "cancel": #"{"id":"%s","result":{}}"#])
        let client = CodexClient(locations: tools.locations, environment: tools.environment) { page in
            #expect(page.absoluteString == "https://example.invalid/open")
            try refusal.map(Result<Void, Errno>.failure)?.get()
        }
        defer { await client.shutdown() }
        let failure = await AccountError.failure { () async throws(AccountError) in try await client.authenticate(id: UUID(), as: nil) }
        expectNoDifference(failure?.is(\.signInPageUnopened), refusal.map { _ in true })
        let canceled = try tools.log(of: "codex").filter { frame in frame.contains("cancel") }
        expectNoDifference(canceled.map { frame in frame.contains(#""loginId":"ours""#) }, refusal == nil ? [] : [true])
    }

    @Test func damagedActiveCodexLoginLeavesOtherAccountsWritable() async throws {
        let (tools, saved) = (try Tools(), UUID())
        let login = try await tools.codexLogin(UUID())
        try await CodexLogin.file(in: tools.home.appending(path: ".codex")).write(Data(#"{"auth_mode":"chatgpt","tokens":{"account_id":"org"}}"#.utf8))
        try await tools.codex.write(login, to: .saved(saved))
        expectNoDifference(try CodexLogin.stored(in: tools.locations.codexHome(saved)).held?.identity.accountID, "ada")
    }

    @Test func refusedSwitchStartsTheDaemonAgainWithItsFeatures() async throws {
        let tools = try Tools()
        try await tools.install("codex", #"printf '%s\n' "$*" >> "$0.log""#)
        try await tools.home.appending(path: ".codex/app-server-daemon/settings.json").write(Data(#"{"featureOverrides":{"zeta":false,"alpha":true}}"#.utf8))
        let refusal = await #expect(throws: AccountError.self) { try await tools.codex.pausingServices { () async throws(AccountError) -> Void in throw .keyringStorage } }
        #expect(try #require(refusal).is(\.keyringStorage))
        expectNoDifference(
            try tools.log(of: "codex"), ["app-server daemon version", "app-server daemon stop", "-c features.alpha=true -c features.zeta=false app-server daemon start"])
    }

    @Test func bothCodexLocksHoldUntilTheSwitchEnds() async throws {
        let tools = try Tools()
        try await tools.installPeer("codex", answering: ["config": #"{"id":"%s","result":{"config":{}}}"#])
        let locks = ["auth.json.lock", "auth.lock"].map { name in tools.home.appending(components: ".codex", name) }
        @Sendable func available() throws(AccountError) -> [Bool] {
            try AccountError.catching { try locks.map { lock in try OwnedFileDescriptor.tryOpenLocked(at: lock.localPath) != nil } }
        }
        let client = tools.codex
        defer { await client.shutdown() }
        let held = try await client.locking([.active]) { () async throws(AccountError) in try available() }
        expectNoDifference(held, [false, false])
        expectNoDifference(try available(), [true, true])
    }

    @Test(arguments: [false, true]) func internalCodexRefusalAsksWhetherTheLoginEnded(ended: Bool) async throws {
        let (tools, id) = (try Tools(), UUID())
        try await tools.installPeer(
            "codex",
            answering: [
                "rateLimits": #"{"id":"%s","error":{"code":-32603,"message":"renew"}}"#, #""refreshToken":true"#: #"{"id":"%s","result":{"requiresOpenaiAuth":\#(ended)}}"#,
                "refreshToken": #"{"id":"%s","result":{"requiresOpenaiAuth":false}}"#
            ])
        let login = try await tools.codexLogin(id)
        let client = tools.codex
        defer { await client.shutdown() }
        let read = try await client.usage(of: Account(id: id, provider: .openAI, identity: login.identity), in: .saved(id))
        let refusal = try #require(await AccountError.failure { () async throws(AccountError) in _ = try await read() })
        expectNoDifference(refusal.signIn, ended ? .ended : nil)
        #expect(refusal.isInternalRefusal != ended)
        #expect(try !tools.log(of: "codex").contains { frame in frame.contains("jsonrpc") })
    }
}
