internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import InMemoryTracing
internal import Observation
internal import Synchronization
internal import TestSupport
internal import Testing
internal import Tracing

@testable import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

private nonisolated struct SignedIn: ProviderLogin {
    let identity: AccountIdentity
    var renewed: Date?
}

private actor InMemoryClient: ProviderClient {
    nonisolated static let provider = Provider.claude

    var remembered: SignedIn?
    private var logins: [LoginStore: SignedIn]
    private let signsInAs: AccountIdentity?
    private let refusesWrites: Bool
    private let unreleasable: UUID?
    private let changes = AsyncStream<Void>.makeStream()
    private var stuck: (entered: Deferred<Void, Never>, release: Deferred<Void, Never>)?
    private let readUsage: @Sendable (UUID) async throws -> AccountUsage

    init(
        _ logins: [LoginStore: SignedIn], signsInAs: AccountIdentity? = nil, refusesWrites: Bool = false, unreleasable: UUID? = nil,
        readUsage: @escaping @Sendable (UUID) async throws -> AccountUsage = { _ in AccountUsage(observedAt: .testEpoch) }
    ) { (self.logins, self.signsInAs, self.refusesWrites, self.unreleasable, self.readUsage) = (logins, signsInAs, refusesWrites, unreleasable, readUsage) }

    func login(in store: LoginStore) -> SignedIn? { logins[store] }

    func read(_ store: LoginStore) async -> StoredLogin<SignedIn> {
        stuck?.entered.resolve()
        _ = await withTaskCancellationShield { await stuck?.release.outcome() }
        return logins[store].map(StoredLogin.held) ?? .ended(.missing, of: nil)
    }

    func reportChange(answeringAfter release: Deferred<Void, Never>) async {
        let entered = Deferred<Void, Never>()
        stuck = (entered, release)
        changes.continuation.yield()
        _ = await entered.outcome()
    }

    func write(_ login: SignedIn, to store: LoginStore) throws(AccountError) {
        switch store {
        case .active where refusesWrites: throw .keyringStorage
        case .active, .saved: logins[store] = login
        }
    }

    func releaseStore(id: UUID) throws(AccountError) {
        switch id {
        case unreleasable: throw .keyringStorage
        default: logins[.saved(id)] = nil
        }
    }

    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [changes.stream.mapError { failure -> any Error in failure }] }

    func authenticate(id: UUID, as _: AccountIdentity?) throws(AccountError) {
        switch signsInAs {
        case let identity?: logins[.saved(id)] = SignedIn(identity: identity)
        case nil: throw .keyringStorage
        }
    }

    func endLogin(of account: Account, in store: LoginStore) async throws(AccountError) {
        switch try await read(store).hasLoginToRemove(of: account, in: store) {
        case true: logins[store] = nil
        case false: break
        }
    }

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        let login = try await read(store).login(of: account, in: store)
        return { [readUsage] () async throws(AccountError) in (login.identity, try await AccountError.catching { try await readUsage(account.id) }) }
    }
}

@MainActor private struct Running {
    let store: AccountStore
    let client: InMemoryClient
    let conditions: AsyncStream<RefreshSchedule.Conditions>.Continuation

    static func store(
        _ emails: [String], active: String? = nil, usage: AccountUsage = AccountUsage(observedAt: .testEpoch), signsInAs: String? = nil, refusesWrites: Bool = false, concurrentReads: Int = 2,
        tracer: any Tracer = NoOpTracer(), clock: some Clock<Duration> = SuspendingClock(), folder: URL,
        readUsage: @escaping @Sendable (UUID) async throws -> AccountUsage = { _ in AccountUsage(observedAt: .testEpoch) }, _ body: (Running) async throws -> Void
    ) async throws {
        let models = try emails.map { email in AccountModel(Account(id: UUID(), provider: .claude, identity: try identity(email)), usage: usage) }
        let records = try JSONEncoder().encode(["records": models])
        try records.write(to: folder.appending(path: "accounts.json"))
        let logins =
            try models.map { model in (LoginStore.saved(model.id), SignedIn(identity: model.account.identity)) }
            + (active.map { email in [(.active, SignedIn(identity: try identity(email), renewed: .testEpoch))] } ?? [])
        let client = InMemoryClient(Dictionary(uniqueKeysWithValues: logins), signsInAs: try signsInAs.map(identity), refusesWrites: refusesWrites, readUsage: readUsage)
        let start = clock.now
        let store = AccountStore(state: folder, concurrentReads: concurrentReads, tracer: tracer, now: { .testEpoch.addingTimeInterval(start.duration(to: clock.now) / .seconds(1)) })
        let conditions = AsyncStream<RefreshSchedule.Conditions>.makeStream()
        let work = Task { await store.run(clients: { [client] }, conditions: conditions.stream, clock: clock) }
        defer {
            work.cancel()
            await work.value
        }
        await until { store.phase.is(\.ready) }
        try await body(Running(store: store, client: client, conditions: conditions.continuation))
    }

    static func identity(_ email: String) throws -> AccountIdentity { try AccountIdentity(accountID: email, organizationID: nil, email: email, plan: nil) }

    func account(_ email: String) throws -> AccountModel { try #require(store.accounts.first { model in model.account.identity.email == email }) }

    var active: String? { store.accounts.first(where: \.isActive)?.account.identity.email }

    static func until(_ isMet: @escaping @MainActor @Sendable () -> Bool) async { _ = await Observations(isMet).contains(true) }

    func settled(_ model: AccountModel) async { await Self.until { model.running == nil } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct AccountStoreTests {

    // --- [SWITCHES]

    @Test func switchMovesTheActiveLoginAndSavesTheOutgoingOne() async throws {
        try await Running.store(["ada", "bo"], active: "ada", folder: TemporaryFolder.current.url) { running in
            let (ada, bo) = try (running.account("ada"), running.account("bo"))
            running.store.activate(bo)
            await running.settled(bo)
            expectNoDifference(running.active, "bo")
            let (active, outgoing) = (await running.client.login(in: .active), await running.client.login(in: .saved(ada.id)))
            expectNoDifference(active?.identity.email, "bo")
            expectNoDifference(outgoing?.renewed, .testEpoch)
        }
    }

    @Test func failedSwitchKeepsTheEarlierAccountAndShowsItsReason() async throws {
        try await Running.store(["ada", "bo"], active: "ada", refusesWrites: true, folder: TemporaryFolder.current.url) { running in
            let bo = try running.account("bo")
            running.store.activate(bo)
            await running.settled(bo)
            expectNoDifference(running.active, "ada")
            let cause = try #require(bo.failure).cause
            #expect(cause.is(\.keyringStorage))
            expectNoDifference(bo.failure?.operation, .activate)
        }
    }

    @Test func requestedSwitchEndsWithTheAccountOrWithItsReason() async throws {
        try await Running.store(["ada", "bo"], active: "ada", folder: TemporaryFolder.current.url) { running in
            let account = try await running.store.switchAccount(to: running.account("bo").id)
            #expect(account.isActive)
            expectNoDifference(running.active, "bo")
            await #expect(throws: AccountError.self) { try await running.store.switchAccount(to: UUID()) }
        }
        try await Running.store(["ada", "bo"], active: "ada", refusesWrites: true, folder: TemporaryFolder.current.url) { running in
            let id = try running.account("bo").id
            let refusal = await #expect(throws: AccountError.self) { try await running.store.switchAccount(to: id) }
            #expect(try #require(refusal).cause.is(\.keyringStorage))
        }
    }

    // --- [USAGE]

    @Test func requestedUsageIsTheReadingOrAnErrorAndNeverZeroForNothingRead() async throws {
        let window = try RateLimitWindow(kind: .weekly, percent: 40, resetsAt: nil, observedAt: .testEpoch)
        try await Running.store(
            ["ada"], active: "ada", folder: TemporaryFolder.current.url, readUsage: { _ in AccountUsage(windows: [window], observedAt: .testEpoch) },
            { running in
                let used = try await running.store.readUse(of: running.account("ada").id)
                expectNoDifference(used, 0.4)
            })
        try await Running.store(
            ["ada"], active: "ada", usage: AccountUsage(windows: [window], observedAt: .testEpoch), folder: TemporaryFolder.current.url, readUsage: { _ in throw CancellationError() },
            { running in
                let account = try running.account("ada")
                let refusal = await #expect(throws: AccountError.self) { try await running.store.readUse(of: account.id) }
                #expect(try #require(refusal).isCancellation)
            })
        try await Running.store(
            ["ada"], active: "ada", usage: AccountUsage(windows: [window], observedAt: .testEpoch), folder: TemporaryFolder.current.url,
            readUsage: { _ in AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2)) },
            { running in
                let account = try running.account("ada")
                let refusal = await #expect(throws: AccountError.self) { try await running.store.readUse(of: account.id) }
                #expect(try #require(refusal).is(\.usageUnavailable))
            })
    }

    @Test func readingThatArrivesAfterItsOperationWasReplacedIsDropped() async throws {
        let (calls, reply) = Call<UUID, AccountUsage>.held()
        @Sendable func readUsage(_ id: UUID) async throws -> AccountUsage { try await withTaskCancellationShield { try await reply(id) } }
        try await Running.store(["ada", "bo"], active: "ada", folder: TemporaryFolder.current.url, readUsage: readUsage) { running in
            let bo = try running.account("bo")
            var arrivals = calls.makeAsyncIterator()
            running.store.checkUsage(bo)
            let (late, replaced) = (try #require(await arrivals.next()), try #require(bo.running))
            running.store.activate(bo)
            try #require(await arrivals.next()).answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2)))
            await running.settled(bo)
            late.answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 1)))
            await replaced.wait()
            expectNoDifference(bo.usage?.balance?.remaining, 2)
        }
    }

    @Test func dueAccountsReadUsageTwoAtATime() async throws {
        let (calls, readUsage) = Call<UUID, AccountUsage>.held()
        try await Running.store((0..<8).map { index in "account-\(index)" }, folder: TemporaryFolder.current.url, readUsage: readUsage) { running in
            running.store.accounts.forEach { running.store.checkUsage($0) }
            var arrivals = calls.makeAsyncIterator()
            let first = [try #require(await arrivals.next()), try #require(await arrivals.next())]
            let third = await Task.withDeadline(in: .milliseconds(50)) { await calls.first { @Sendable _ in true }?.input }.flatMap(\.self)
            expectNoDifference(third, nil)
            first.forEach { call in call.answer(AccountUsage(observedAt: .testEpoch)) }
        }
    }

    @Test func failedReadAndPassedResetRestBeforeTheNextAttempt() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (requests, request) = Call<UUID, AccountUsage>.held()
        let observedAt = Date.testEpoch - 100
        let passed = AccountUsage(windows: [try RateLimitWindow(kind: .weekly, percent: 40, resetsAt: .testEpoch - 50, observedAt: observedAt)], observedAt: observedAt)
        try await confirmation { read in
            @Sendable func readUsage(_ id: UUID) async throws -> AccountUsage {
                read()
                return try await request(id)
            }
            try await Running.store(["ada"], active: "ada", usage: passed, clock: HeldClock(pause: pause), folder: TemporaryFolder.current.url, readUsage: readUsage) { running in
                var waits = pauses.makeAsyncIterator()
                running.conditions.yield(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
                let attempt = try #require(await requests.first { @Sendable _ in true })
                let pending = try #require(await waits.next())
                defer { withExtendedLifetime(pending) {} }
                attempt.refuse(AccountError.usageUnavailable(.claude))
                let rest = try #require(await waits.next())
                expectNoDifference(rest.input, RefreshSchedule.spacing.active)
            }
        }
    }

    @Test func refreshReadsEveryAccountOfAProviderWhateverItsAgeAndEndsWithTheLast() async throws {
        let reads = Mutex<[UUID: Int]>([:])
        try await Running.store(
            ["ada", "bo", "cy"], active: "ada", folder: TemporaryFolder.current.url,
            readUsage: { id in
                reads.withLock { reads in reads[id, default: 0] += 1 }
                return AccountUsage(observedAt: .testEpoch)
            },
            { running in
                await running.store.checkUsage(of: .claude)
                expectNoDifference(reads.withLock(\.self), Dictionary(uniqueKeysWithValues: running.store.accounts.ids.map { ($0, 1) }))
            })
    }

    @Test func openedMenuMovesTheNextReadForward() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        try await Running.store(["ada"], active: "ada", clock: HeldClock(pause: pause), folder: TemporaryFolder.current.url) { running in
            running.conditions.yield(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
            let rest = await pauses.first { @Sendable _ in true }
            defer { withExtendedLifetime(rest) {} }
            expectNoDifference(rest?.input, RefreshSchedule.spacing.inactive)
            running.store.menuOpened()
            let next = await Task.withDeadline(in: .seconds(3)) { await pauses.first { @Sendable _ in true } }.flatMap(\.self)
            expectNoDifference(next?.input, RefreshSchedule.spacing.active)
        }
    }

    // --- [SIGN_IN]

    @Test func newSignInAddsOneAccountAndReleasesNoSavedLogin() async throws {
        try await Running.store(["ada"], active: "ada", signsInAs: "cy", folder: TemporaryFolder.current.url) { running in
            running.store.addAccount(.claude)
            await Running.until { running.store.signIn?.phase.is(\.connected) == true }
            expectNoDifference(running.store.accounts.map(\.account.identity.email), ["ada", "cy"])
            expectNoDifference(running.active, "ada")
            let cy = try running.account("cy")
            let saved = await running.client.login(in: .saved(cy.id))
            expectNoDifference(saved?.identity.email, "cy")
        }
    }

    @Test func signInWithAnotherAccountIsRefusedAndLeavesTheSavedLogin() async throws {
        try await Running.store(["ada", "bo"], active: "ada", signsInAs: "cy", folder: TemporaryFolder.current.url) { running in
            let bo = try running.account("bo")
            running.store.signIn(bo)
            await Running.until { running.store.signIn?.phase.is(\.refused) == true }
            expectNoDifference(running.store.signIn?.phase[case: \.refused]?[case: \.signedInToOtherAccount], "cy")
            let saved = await running.client.login(in: .saved(bo.id))
            expectNoDifference(saved?.identity.email, "bo")
            expectNoDifference(running.store.accounts.count, 2)
        }
    }

    // --- [TRACES]

    @Test func failedOperationsEndTheirSpansWithTheirErrors() async throws {
        let tracer = InMemoryTracer()
        try await Running.store(["ada", "bo"], active: "ada", signsInAs: "cy", refusesWrites: true, tracer: tracer, folder: TemporaryFolder.current.url) { running in
            let bo = try running.account("bo")
            running.store.activate(bo)
            await running.settled(bo)
            running.store.checkUsage(bo)
            await running.settled(bo)
            running.store.signIn(bo)
            await Running.until { running.store.signIn?.phase.is(\.refused) == true }
            await running.settled(bo)
        }
        try await Running.store([], tracer: tracer, folder: TemporaryFolder.current.url) { running in
            running.store.addAccount(.claude)
            let signIn = try #require(running.store.signIn)
            await signIn.run.wait()
        }
        let spans = Dictionary(grouping: tracer.finishedSpans, by: \.operationName)
        func failures(_ operation: AccountOperation) -> [Bool] { (spans[operation.rawValue] ?? []).map { span in span.status?.code == .error && !span.errors.isEmpty } }
        expectNoDifference(failures(.activate), [true])
        expectNoDifference(failures(.signIn), [true, true])
        expectNoDifference(Set(failures(.refresh)), [false])
    }

    // --- [REMOVAL]

    @Test func removalTakesTheAccountOutOfTheStoredFile() async throws {
        let folder = try TemporaryFolder.current.url
        try await Running.store(["ada", "bo"], active: "ada", folder: folder) { running in
            let bo = try running.account("bo")
            running.store.remove(bo, from: bo.loginStore)
            await Running.until { running.store.accounts.count == 1 }
        }
        expectNoDifference(AccountStore(state: folder).accounts.map(\.account.identity.email), ["ada"])
        try await Running.store(["ada", "bo"], active: "ada", folder: folder) { running in
            let bo = try running.account("bo")
            let confirmed = bo.loginStore
            try await running.client.write(SignedIn(identity: bo.account.identity), to: .active)
            running.store.remove(bo, from: confirmed)
            await running.settled(bo)
            expectNoDifference(bo.failure?.operation, .remove)
            #expect(try #require(bo.failure).cause.is(\.activeAccountChanged))
            let active = await running.client.login(in: .active)
            expectNoDifference(active?.identity.email, "bo")
            expectNoDifference(running.store.accounts.count, 2)
        }
    }

    @Test func storeThatCannotBeReleasedLeavesNoOtherOneOnDisk() async throws {
        let folder = try TemporaryFolder.current.url
        let kept = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let orphans = [kept, UUID(), UUID()]
        let stores = orphans.map { id in folder.appending(components: "Accounts", id.uuidString, directoryHint: .isDirectory) }
        try stores.forEach { store in try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true) }
        let store = AccountStore(state: folder)
        let work = Task { await store.run(clients: { [InMemoryClient([:], unreleasable: kept)] }, conditions: AsyncStream.makeStream().stream) }
        await Running.until { store.phase.is(\.ready) }
        expectNoDifference(stores.map { store in FileManager.default.fileExists(atPath: store.path(percentEncoded: false)) }, [true, false, false])
        work.cancel()
        await work.value
    }

    // --- [LIFECYCLE]

    @Test func quittingSavesAccountsWhileOneWatcherStillRuns() async throws {
        let folder = try TemporaryFolder.current.url
        let (release, ended) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let client = InMemoryClient([.active: SignedIn(identity: try Running.identity("ada"))])
        let store = AccountStore(state: folder)
        let work = Task { await store.run(clients: { [client] }, conditions: AsyncStream.makeStream().stream, shutDownWithin: .milliseconds(50)) }
        await Running.until { store.phase.is(\.ready) }
        await client.reportChange(answeringAfter: release)
        work.cancel()
        Task {
            await work.value
            ended.resolve()
        }
        let quit = await Task.withDeadline(in: .seconds(3)) { await ended.outcome() }.flatMap(\.self)
        release.resolve()
        #expect(quit != nil)
        expectNoDifference(AccountStore(state: folder).accounts.map(\.account.identity.email), ["ada"])
    }

    // --- [PERSISTENCE]

    @Test func unreadableFileStaysAsItIsAndStopsTheStore() async throws {
        let file = try TemporaryFolder.current.url.appending(path: "accounts.json")
        try Data("{".utf8).write(to: file)
        let store = try AccountStore(state: TemporaryFolder.current.url)
        await store.run(clients: { () async throws(AccountError) in throw .keyringStorage }, conditions: AsyncStream.makeStream().stream)
        let reason = try #require(store.phase[case: \.unavailable])
        #expect(reason.is(\.decoding))
        expectNoDifference(try Data(contentsOf: file), Data("{".utf8))
    }
}
