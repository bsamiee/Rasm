internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import JSONRPC
internal import Processes
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import Relay

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ProviderClientTests: Sendable {
    private let home: URL
    private let environment: [Subprocess.Environment.Key: String]
    private let locations: FileLocations

    init() throws {
        home = try TemporaryFolder.current.url.canonical()
        let folder = try home.localPath
        environment = [
            "HOME": folder.string, "XDG_STATE_HOME": folder.appending("state").string, "XDG_CONFIG_HOME": folder.string, "XDG_CACHE_HOME": folder.string, "XDG_DATA_HOME": folder.string,
            "CODEX_HOME": folder.appending(".codex").string, "PATH": folder.string
        ]
        locations = FileLocations(state: home, environment: environment)
    }

    private func codex(opening: @escaping @Sendable (URL) async throws(any Error) -> Void = { _ in Issue.record("Codex opened a page") }) -> CodexClient {
        CodexClient(locations: locations, environment: environment, clients: { _ in [] }, opening: opening)
    }

    private func install(_ name: String, _ script: String) async throws {
        let bash = try await Executable.name("bash").resolveExecutablePath(in: .inherit)
        try await home.appending(path: name).write(Data("#!\(bash.string)\nset -euo pipefail\n\(script)\n".utf8), permissions: .ownerReadWriteExecute)
    }

    private func run<Value: Sendable>(until ready: NamedPipe?, releasing gate: NamedPipe? = nil, _ operation: @escaping @Sendable () async -> Value) async throws -> Value {
        switch ready {
        case nil: return await operation()
        case let ready?:
            defer { extendLifetime((ready, gate)) }
            let task = Task { await operation() }
            let signal = await Result { try await ready.descriptor.chunks().first { _ in true } }
            task.cancel()
            gate?.send()
            let value = await task.value
            expectNoDifference(try signal.get(), Data("R".utf8))
            return value
        }
    }

    private func exchange(
        _ name: String, answering reply: @escaping @Sendable (String, JSONValue?) -> String, during operation: @escaping @Sendable () async throws -> Void
    ) async throws -> [[String: JSONValue]] {
        let requests = try NamedPipe("\(name).in")
        let replies = try NamedPipe("\(name).out")
        try await install(
            name,
            #"""
            exec 3>"${0}.in" 4<"${0}.out"
            while IFS= read -r frame; do
                printf '%s\n' "${frame}" >&3
                IFS= read -r response <&4
                printf '%b' "${response}"
            done
            """#)
        let (input, output) = (requests.descriptor, replies.descriptor)
        defer {
            extendLifetime(requests)
            extendLifetime(replies)
        }
        async let run: Void = {
            let result = await Result(catching: operation)
            _ = try input.writeAll("done\n".utf8)
            try result.get()
        }()
        let lines = try input.chunks().flatMap { $0.async }.lines.prefix(while: { $0 != "done" })
        let frames = try await Array(
            lines.map { @Sendable line in
                var frame = try JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8))
                let method = try #require(frame["method"]?.string)
                let id = method == "initialized" ? nil : try #require(frame.removeValue(forKey: "id")?.string)
                let response = id.map { reply(method, frame["params"]).replacing("%s", with: $0) + #"\n"# } ?? ""
                _ = try output.writeAll("\(response)\n".utf8)
                return (id: id, request: frame)
            })
        try await run
        let ids = frames.compactMap(\.id)
        #expect(!ids.contains(""))
        expectNoDifference(Set(ids).count, ids.count)
        return frames.map(\.request)
    }

    private var initialization: [[String: JSONValue]] {
        let identity = AppIdentity.current
        let title = CodexProtocol.InitializeParams.ClientInfo().title
        let info = ["name": identity.identifier, "version": identity.version, "title": title].compactMapValues { $0.map(JSONValue.string) }
        return [["method": .string("initialize"), "params": .object(["clientInfo": .object(info), "capabilities": .object(["experimentalApi": .bool(true)])])], ["method": .string("initialized")]]
    }

    private func log(of name: String) throws -> [String] { try String(contentsOf: home.appending(path: "\(name).log"), encoding: .utf8).split(separator: "\n").map(String.init) }

    private func codexLogin(_ id: UUID) async throws -> CodexLogin {
        let claims = Data(#"{"email":"ada","https://api.openai.com/auth":{"chatgpt_user_id":"ada"}}"#.utf8).base64EncodedString().replacing("=", with: "")
        try await CodexLogin.file(in: locations.codexHome(id)).write(Data(#"{"auth_mode":"chatgpt","tokens":{"id_token":"a.\#(claims).c","account_id":"org"}}"#.utf8))
        return try #require(try CodexLogin.stored(in: locations.codexHome(id)).held)
    }

    // --- [TOOLS]

    @Test func canceledReadEndsTheToolAndTheProcessesItStarted() async throws {
        let worker = try NamedPipe("worker", .readOnly)
        let gate = try NamedPipe("gate")
        defer { gate.send() }
        try await install(
            "colab",
            #"""
            (trap "" TERM; exec 3>"${HOME}/worker"; printf W >&3; printf R >"${HOME}/ready"; read -r _ <"${HOME}/gate") &
            wait
            """#)
        try await locations.colabActiveFile.write(Data(#"{"type":"authorized_user","account":"ada","refresh_token":"token"}"#.utf8))
        let read = try await ColabClient(locations: locations, environment: environment).usage(of: .init("ada", provider: .colab), in: .active)
        let reading = try await run(until: NamedPipe("ready")) { await Result { () async throws(AccountError) in try await read().1 } }
        #expect(reading[case: \.failure]?.isCancellation == true)
        let last = try await #require(throws: LinePeer.Truncated.self) { try await worker.line() }
        #expect(last.text == "W")
    }

    private enum Exit: CaseIterable, Codable, Sendable { case signedIn, refused, canceled, undeletable }

    @Test(arguments: Exit.allCases) private func colabSignInKeepsItsLoginAloneInAPrivateFolder(exit: Exit) async throws {
        let id = UUID()
        let ready = exit == .canceled ? try NamedPipe("ready") : nil
        let gate = try ready.map { _ in try NamedPipe("gate") }
        defer { gate?.send() }
        let file = locations.colabFile(id)
        let login = #"{"type":"authorized_user","account":"ada@example.com","refresh_token":"synthetic"}"#
        let ending =
            switch exit {
            case .signedIn: #"printf '%s' '\#(login)' > "${CLOUDSDK_CONFIG}/application_default_credentials.json""#
            case .refused: "exit 23"
            case .canceled: #"printf R >"${HOME}/ready"; read -r _ <"${HOME}/gate""#
            case .undeletable: "/bin/mkdir kept; : > kept/file; /bin/chmod 500 kept; exit 23"
            }
        try await install("gcloud", #"printf '%s\n' "${CLOUDSDK_CONFIG}" "${PWD}" "$@" > "${0}.log"; \#(ending)"#)
        let client = ColabClient(locations: locations, environment: environment)
        let identity = try AccountIdentity(email: "ada@example.com")
        let failure = try await run(until: ready) { await AccountError.failure { () async throws(AccountError) in try await client.authenticate(id: id, as: identity) } }
        let folder = file.deletingLastPathComponent()
        expectNoDifference(try file.contents(), exit == .signedIn ? Data(login.utf8) : nil)
        expectNoDifference(failure?.isCancellation, exit == .signedIn ? nil : exit == .canceled)
        expectNoDifference(failure?.errors.first?[case: \.process]?[case: \.exit]?.1, exit == .refused || exit == .undeletable ? .exited(23) : nil)
        expectNoDifference(failure?.errors.dropFirst().map { $0.is(\.file) } ?? [], exit == .undeletable ? [true] : [])
        let arguments = try log(of: "gcloud")
        let staging = FilePath(try #require(arguments.first))
        expectNoDifference(staging.removingLastComponent(), try folder.localPath)
        expectNoDifference(arguments.dropFirst().first, staging.string)
        let scopes = "openid,https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/userinfo.email,https://www.googleapis.com/auth/colaboratory"
        expectNoDifference(Array(arguments.dropFirst(2)), ["auth", "application-default", "login", "ada@example.com", "--scopes=\(scopes)"])
        let remaining: [String] =
            switch exit {
            case .signedIn: ["adc.json"]
            case .undeletable: [try #require(staging.lastComponent).string]
            case .refused, .canceled: []
            }
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        expectNoDifference(contents.map(\.lastPathComponent), remaining)
        expectNoDifference(try folder.status()?.permissions, .ownerReadWriteExecute)
    }

    @Test func leadingConnectionFailureOutranksItsCleanup() async throws {
        let tool = ProviderTool(.openAI, .name("codex"), environment: environment)
        let missing = await #expect(throws: SubprocessError.self) { try await tool.executable.resolveExecutablePath(in: .custom(environment)) }
        let refused = JSONRPCError.refused(.init(code: .internalError, message: "refused"))
        let held = JSONRPCError.exited(.exited(1), standardError: "Your account is on hold https://example.invalid/appeal")
        let failures = [JSONRPCError.process(try #require(missing)), held, refused, .cancelled].map { tool.connectionFailure(.aggregate([$0, .closed])) }
        expectNoDifference(failures[0].cause[case: \.notInstalled], .openAI)
        expectNoDifference(failures[1].cause[case: \.accountOnHold]?.absoluteString, "https://example.invalid/appeal")
        #expect(failures[2].isInternalRefusal)
        #expect(failures[3].isCancellation)
        #expect(failures.allSatisfy { $0.errors.count == 2 })
        #expect(failures.allSatisfy { $0.errors.last?[case: \.rpc]?.is(\.closed) == true })
        let expired = failures[2].replacingCause(with: .signInRequired(.openAI, .ended))
        expectNoDifference(expired.signIn, .ended)
        #expect(expired.errors.last?[case: \.rpc]?.is(\.closed) == true)
        #expect(!tool.connectionFailure(.aggregate([.closed, refused])).isInternalRefusal)
        #expect(AccountError(Errno.canceled).isCancellation)
    }

    @Test(arguments: [false, true]) func antigravitySignInSpeaksVersionedMessages(refused: Bool) async throws {
        let client = AntigravityClient(locations: locations, environment: environment)
        let frames = try await exchange("agy") { method, _ in
            let reply = method == "authenticate" && refused ? #""error":{"code":-32603,"message":"declined"}"# : #""result":{}"#
            return #"{"jsonrpc":"2.0","id":"%s",\#(reply)}"#
        } during: {
            defer { await client.shutdown() }
            let refusal = await AccountError.failure { () async throws(AccountError) in try await client.authenticate(id: UUID(), as: nil) }
            expectNoDifference(refusal?.isInternalRefusal, refused ? true : nil)
        }
        var parameters: [String: JSONValue] = ["protocolVersion": .integer(1), "clientCapabilities": .object([:])]
        parameters["clientInfo"] = AppIdentity.current.version.map { .object(["name": .string(AppIdentity.current.identifier), "version": .string($0)]) }
        expectNoDifference(
            frames,
            [
                ["jsonrpc": .string("2.0"), "method": .string("initialize"), "params": .object(parameters)],
                ["jsonrpc": .string("2.0"), "method": .string("authenticate"), "params": .object(["methodId": .string("oauth-personal")])]
            ])
    }

    // --- [CODEX]

    private enum Login: CaseIterable, Codable, Sendable { case completed, unopened, cancelRefused }

    @Test(arguments: Login.allCases) private func codexSignInTakesAnEarlyCompletionAndCancelsItsOwnLogin(login: Login) async throws {
        let started = [
            #"{"method":"account/login/completed","params":{"loginId":"other","success":false,"error":"unrelated"}}"#,
            #"{"method":"account/login/completed","params":{"loginId":"ours","success":true}}"#, #"{"id":"%s","result":{"loginId":"ours","authUrl":"https://example.invalid/open"}}"#
        ]
        let frames = try await exchange("codex") { method, _ in
            switch method {
            case "account/login/start": started.joined(separator: #"\n"#)
            case "account/login/cancel" where login == .cancelRefused: #"{"id":"%s","error":{"code":-32603,"message":"cancel refused"}}"#
            default: #"{"id":"%s","result":{}}"#
            }
        } during: {
            await confirmation { opened in
                let client = codex { page in
                    opened()
                    expectNoDifference(page.absoluteString, "https://example.invalid/open")
                    let outcome: Result<Void, Errno> = login == .completed ? .success(()) : .failure(.permissionDenied)
                    try outcome.get()
                }
                defer { await client.shutdown() }
                let failure = await AccountError.failure { () async throws(AccountError) in try await client.authenticate(id: UUID(), as: nil) }
                expectNoDifference(failure?.cause[case: \.signInPageUnopened]?.absoluteString, login == .completed ? nil : "https://example.invalid/open")
                expectNoDifference(failure?.errors.map(\.isInternalRefusal) ?? [], login == .completed ? [] : [false] + (login == .cancelRefused ? [true] : []))
            }
        }
        let start: [String: JSONValue] = ["method": .string("account/login/start"), "params": .object(["type": .string("chatgpt")])]
        let cancel: [String: JSONValue] = ["method": .string("account/login/cancel"), "params": .object(["loginId": .string("ours")])]
        expectNoDifference(frames, initialization + (login == .completed ? [start] : [start, cancel]))
    }

    @Test func damagedActiveCodexLoginLeavesOtherAccountsWritable() async throws {
        let saved = UUID()
        let login = try await codexLogin(UUID())
        try await CodexLogin.file(in: home.appending(path: ".codex")).write(Data(#"{"auth_mode":"chatgpt","tokens":{"account_id":"org"}}"#.utf8))
        try await codex().write(login, to: .saved(saved))
        expectNoDifference(try CodexLogin.stored(in: locations.codexHome(saved)).held?.identity.accountID, "ada")
    }

    private enum Interruption: String, CaseIterable, Codable, Sendable { case version, stop, refused, restart }

    @Test(arguments: Interruption.allCases) private func interruptedSwitchRestoresOnlyADaemonItStopped(at stage: Interruption) async throws {
        let canceled = stage == .version || stage == .stop
        let ready = canceled ? try NamedPipe("ready") : nil
        let gate = try ready.map { _ in try NamedPipe("gate") }
        try await install(
            "codex",
            #"""
            printf '%s\n' "$*" >> "${0}.log"
            case "${!#}" in
                \#(stage.rawValue)) printf R >"${HOME}/ready"; read -r _ <"${HOME}/gate" ;;
                start) \#(stage == .restart ? "exit 23" : ":") ;;
            esac
            """#)
        try await home.appending(path: ".codex/app-server-daemon/settings.json").write(Data(#"{"featureOverrides":{"zeta":false,"alpha":true}}"#.utf8))
        let writes = Recorded<Void>()
        let refusal = try await run(until: ready, releasing: gate) {
            await AccountError.failure { () async throws(AccountError) in
                try await codex().pausingServices { () async throws(AccountError) -> Void in
                    writes.append(())
                    throw .keyringStorage
                }
            }
        }
        let failure = try #require(refusal)
        expectNoDifference(failure.isCancellation, canceled)
        expectNoDifference(failure.cause.is(\.keyringStorage), !canceled)
        expectNoDifference(failure.errors.count, stage == .restart ? 2 : 1)
        expectNoDifference(failure.errors.last?[case: \.process]?[case: \.exit]?.1, stage == .restart ? .exited(23) : nil)
        expectNoDifference(writes.elements.count, canceled ? 0 : 1)
        let restart = ["app-server daemon stop", "-c features.alpha=true -c features.zeta=false app-server daemon start"]
        expectNoDifference(try log(of: "codex"), ["app-server daemon version"] + (stage == .version ? [] : restart))
    }

    @Test func bothCodexLocksHoldUntilTheSwitchEnds() async throws {
        let locks = ["auth.json.lock", "auth.lock"].map { name in home.appending(components: ".codex", name) }
        @Sendable func available() throws(AccountError) -> [Bool] { try AccountError.catching { try locks.map { lock in try OwnedFileDescriptor.tryOpenLocked(at: lock.localPath) != nil } } }
        let frames = try await exchange("codex") { _, _ in
            #"{"id":"%s","result":{"config":{}}}"#
        } during: {
            let client = codex()
            defer { await client.shutdown() }
            let held = try await client.locking([.active]) { () async throws(AccountError) in try available() }
            expectNoDifference(held, [false, false])
            expectNoDifference(try available(), [true, true])
        }
        expectNoDifference(frames, initialization + [["method": .string("config/read"), "params": .object(["includeLayers": .bool(false)])]])
    }

    @Test(arguments: [false, true]) func internalCodexRefusalAsksWhetherTheLoginEnded(ended: Bool) async throws {
        let id = UUID()
        let login = try await codexLogin(id)
        let frames = try await exchange("codex") { method, params in
            switch method {
            case "account/rateLimits/read": #"{"id":"%s","error":{"code":-32603,"message":"renew"}}"#
            case "account/read": #"{"id":"%s","result":{"requiresOpenaiAuth":\#(params?["refreshToken"] == .bool(true) && ended)}}"#
            default: #"{"id":"%s","result":{}}"#
            }
        } during: {
            let client = codex()
            defer { await client.shutdown() }
            let read = try await client.usage(of: Account(id: id, provider: .openAI, identity: login.identity), in: .saved(id))
            let refusal = try #require(await AccountError.failure { () async throws(AccountError) in _ = try await read() })
            expectNoDifference(refusal.signIn, ended ? .ended : nil)
            #expect(refusal.isInternalRefusal != ended)
        }
        let limits: [String: JSONValue] = ["method": .string("account/rateLimits/read"), "params": .object(["excludeResetCreditDetails": .bool(true)])]
        func account(_ refresh: Bool) -> [String: JSONValue] { ["method": .string("account/read"), "params": .object(["refreshToken": .bool(refresh)])] }
        let requests = Array(frames.dropFirst(initialization.count))
        expectNoDifference(Array(frames.prefix(initialization.count)), initialization)
        expectNoDifference(requests.count, 3)
        #expect(requests.contains(account(false)))
        expectNoDifference(requests.filter { $0 != account(false) }, [limits, account(true)])
    }
}
