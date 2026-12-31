internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Files
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import InMemoryTracing
internal import Observation
internal import SwiftUI
internal import Synchronization
internal import TestSupport
internal import Testing
internal import Tracing
internal import UserNotifications

@testable internal import Hosting
@testable internal import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

private nonisolated struct SignedIn: ProviderLogin {
    let identity: AccountIdentity
    var renewed: Date?
}

private actor InMemoryClient: ProviderClient {
    enum Event { case read, shutdown }

    nonisolated static let provider = Provider.claude

    var remembered: SignedIn?
    let stopped = Deferred<Void, Never>()
    private(set) var events: [Event] = []
    private var logins: [LoginStore: SignedIn]
    private let signsInAs: AccountIdentity?
    private let refusesWrites: Bool
    private let unreleasable: UUID?
    private let changes = AsyncStream<Void>.makeStream()
    private var stuck: (entered: Deferred<Void, Never>, release: Deferred<Void, Never>, answer: StoredLogin<SignedIn>?)?
    private let readUsage: @Sendable (UUID) async throws -> AccountUsage

    init(
        _ logins: [LoginStore: SignedIn], signsInAs: AccountIdentity? = nil, refusesWrites: Bool = false, unreleasable: UUID? = nil,
        readUsage: @escaping @Sendable (UUID) async throws -> AccountUsage = { _ in AccountUsage(observedAt: .testEpoch) }
    ) { (self.logins, self.signsInAs, self.refusesWrites, self.unreleasable, self.readUsage) = (logins, signsInAs, refusesWrites, unreleasable, readUsage) }

    func login(in store: LoginStore) -> SignedIn? { logins[store] }

    func read(_ store: LoginStore) async -> StoredLogin<SignedIn> {
        defer { events.append(.read) }
        let held = store == .active ? stuck.take() : nil
        held?.entered.resolve()
        _ = await held?.release.wait()
        return held?.answer ?? logins[store].map(StoredLogin.held) ?? .ended(.missing, of: nil)
    }

    func holdActiveRead(until release: Deferred<Void, Never>, returning answer: StoredLogin<SignedIn>? = nil) -> Deferred<Void, Never> {
        let entered = Deferred<Void, Never>()
        (events, stuck) = ([], (entered, release, answer))
        return entered
    }

    func reportChange() { changes.continuation.yield() }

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

    func endLogin(of _: Account, in store: LoginStore) { logins[store] = nil }

    func shutdown() {
        events.append(.shutdown)
        stopped.resolve()
    }

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        let login = try await read(store).login(of: account, in: store)
        return { [readUsage] () async throws(AccountError) in (login.identity, try await AccountError.catching { try await readUsage(account.id) }) }
    }
}

@MainActor private struct Running {
    let store: AccountStore
    let client: InMemoryClient
    let run: Task<Void, Never>
    let conditions: AsyncStream<RefreshSchedule.Conditions>.Continuation

    static func store(
        _ emails: [String], active: String? = nil, usage: AccountUsage = AccountUsage(observedAt: .testEpoch), signsInAs: String? = nil, refusesWrites: Bool = false,
        tracer: any Tracer = NoOpTracer(), clock: some Clock<Duration> = SuspendingClock(), shutDownWithin limit: Duration = .seconds(5),
        readUsage: @escaping @Sendable (UUID) async throws -> AccountUsage = { _ in AccountUsage(observedAt: .testEpoch) }, _ body: (Running) async throws -> Void
    ) async throws {
        let accounts = try emails.map { email in try Account.named(email) }
        try write(accounts, usage: usage)
        let logins =
            accounts.map { account in (LoginStore.saved(account.id), SignedIn(identity: account.identity)) }
            + (try active.map { email in [(.active, SignedIn(identity: try Account.named(email).identity, renewed: .testEpoch))] } ?? [])
        let client = try InMemoryClient(Dictionary(uniqueKeysWithValues: logins), signsInAs: signsInAs.map { try Account.named($0).identity }, refusesWrites: refusesWrites, readUsage: readUsage)
        let start = clock.now
        let store = try AccountStore(state: TemporaryFolder.current.url, tracer: tracer) { .testEpoch.addingTimeInterval(start.duration(to: clock.now) / .seconds(1)) }
        let conditions = AsyncStream<RefreshSchedule.Conditions>.makeStream()
        try await run(store, through: [client], conditions: conditions.stream, clock: clock, shutDownWithin: limit) { run in
            await until { store.phase.is(\.ready) }
            try await body(Running(store: store, client: client, run: run, conditions: conditions.continuation))
        }
    }

    static func run(
        _ store: AccountStore, through clients: [InMemoryClient], conditions: AsyncStream<RefreshSchedule.Conditions> = AsyncStream.makeStream().stream,
        clock: some Clock<Duration> = SuspendingClock(), shutDownWithin limit: Duration = .seconds(5), _ body: (Task<Void, Never>) async throws -> Void
    ) async throws {
        let run = Task { await store.run(clients: { clients }, conditions: conditions, clock: clock, shutDownWithin: limit) }
        defer {
            run.cancel()
            await run.value
        }
        try await body(run)
    }

    static func write(_ accounts: [Account], usage: AccountUsage? = nil) throws {
        try JSONEncoder().encode(["records": accounts.map { account in AccountRecord(account: account, usage: usage) }]).write(to: TemporaryFolder.current.url.appending(path: "accounts.json"))
    }

    static func saved() throws -> [String?] { try AccountStore(state: TemporaryFolder.current.url).accounts.map(\.account.identity.email) }

    func account(_ email: String) throws -> AccountModel { try #require(store.accounts.first { model in model.account.identity.email == email }) }

    func intent(for model: AccountModel) -> SwitchAccountIntent {
        let intent = SwitchAccountIntent()
        (intent.account, intent.store) = (AccountEntity(model, at: .testEpoch), store)
        return intent
    }

    var active: String? { store.accounts.first(where: \.isActive)?.account.identity.email }

    static func until(_ isMet: @escaping @MainActor @Sendable () -> Bool) async { _ = await Observations(isMet).contains(true) }

    func settled(_ model: AccountModel) async { await Self.until { model.running == nil } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct AccountStoreTests {

    // --- [SWITCHES]

    @Test(arguments: [false, true]) func switchSavesTheOutgoingLoginAndEndsWithTheAccountOrItsReason(refused: Bool) async throws {
        try await Running.store(["ada", "bo"], active: "ada", refusesWrites: refused) { running in
            let (ada, bo) = try (running.account("ada"), running.account("bo"))
            let switched = await Result { () async throws(AccountError) in try await running.store.switchAccount(to: bo.id) }
            #expect((switched[case: \.failure]?.cause.is(\.keyringStorage) == true) == refused)
            expectNoDifference(bo.failure?.operation, refused ? .activate : nil)
            expectNoDifference(running.active, refused ? "ada" : "bo")
            let (active, outgoing) = (await running.client.login(in: .active), await running.client.login(in: .saved(ada.id)))
            expectNoDifference(active?.identity.email, running.active)
            expectNoDifference(outgoing?.renewed, .testEpoch)
            await #expect(throws: AccountError.self) { try await running.store.switchAccount(to: UUID()) }
        }
    }

    @Test func switchAskedWhileRelayStartsWaitsForItsAccounts() async throws {
        let account = try Account.named("bo")
        try Running.write([account])
        let store = try AccountStore(state: TemporaryFolder.current.url)
        let switched = Task.immediate { try await store.switchAccount(to: account.id).isActive }
        try await Running.run(store, through: [InMemoryClient([.saved(account.id): SignedIn(identity: account.identity)])]) { _ in
            let isActive = try await switched.value
            #expect(isActive)
        }
    }

    @Test func canceledIntentLeavesAHeldProviderAtOnceAndTheNextSwitchFollows() async throws {
        let release = Deferred<Void, Never>()
        try await Running.store(["ada", "bo"], active: "ada") { running in
            defer { release.resolve() }
            let bo = try running.account("bo")
            let entered = await running.client.holdActiveRead(until: release)
            let intent = Task { await #expect(throws: AccountError.self) { try await running.intent(for: bo).perform() } }
            _ = await entered.wait()
            let next = Task { try await running.store.switchAccount(to: bo.id).isActive }
            intent.cancel()
            let refusal = await intent.value
            #expect(refusal?.isCancellation == true)
            expectNoDifference(running.active, "ada")
            release.resolve()
            #expect(try await next.value)
        }
    }

    @Test(arguments: [false, true]) func notificationOpensTheMenuWhenPressedOrWhenItsSwitchIsRefused(refused: Bool) async throws {
        try await Running.store(["ada", "bo"], active: "ada", refusesWrites: refused) { running in
            let info = ["account": try running.account("bo").id.uuidString, "provider": Provider.claude.rawValue]
            let (responses, response) = AsyncStream<NotificationDelivery.Response>.makeStream()
            let actions: [NotificationDelivery.Response.Action] = [.chosen("switch"), .dismissed, .opened]
            actions.forEach { action in response.yield(.init(identifier: "reset", category: "switch", information: info, action: action)) }
            response.finish()
            var shown: [Provider?] = []
            await MenuBar(store: running.store).answer(responses) { provider in shown.append(provider) }
            expectNoDifference(shown, refused ? [.claude, .claude] : [.claude])
            expectNoDifference(running.active, refused ? "ada" : "bo")
        }
    }

    // --- [USAGE]

    @Test func requestedUsageIsTheReadingOrItsReasonAndNeverZero() async throws {
        let (calls, readUsage) = Call<UUID, AccountUsage>.held()
        let window = try RateLimitWindow(kind: .weekly, percent: 40, resetsAt: nil, observedAt: .testEpoch)
        try await Running.store(["ada"], active: "ada", readUsage: readUsage) { running in
            let id = try running.account("ada").id
            func requested(_ answer: (Call<UUID, AccountUsage>) -> Void) async throws -> Result<Double, AccountError> {
                let used = Task { await Result { () async throws(AccountError) in try await running.store.readUse(of: id) } }
                answer(try #require(await calls.first { @Sendable _ in true }))
                return await used.value
            }
            let used = try await requested { call in call.answer(AccountUsage(windows: [window], observedAt: .testEpoch)) }
            expectNoDifference(try used.get(), 0.4)
            let canceled = try await requested { call in call.refuse(CancellationError()) }
            #expect(canceled[case: \.failure]?.isCancellation == true)
            let unmetered = try await requested { call in call.answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2))) }
            #expect(unmetered[case: \.failure]?.is(\.usageUnavailable) == true)
        }
    }

    @Test func readingThatArrivesAfterItsOperationWasReplacedIsDropped() async throws {
        let (calls, reply) = Call<UUID, AccountUsage>.held()
        @Sendable func readUsage(_ id: UUID) async throws -> AccountUsage { try await withTaskCancellationShield { try await reply(id) } }
        try await Running.store(["ada", "bo"], active: "ada", readUsage: readUsage) { running in
            let bo = try running.account("bo")
            var arrivals = calls.makeAsyncIterator()
            running.store.checkUsage(bo)
            let (late, replaced) = (try #require(await arrivals.next()), try #require(bo.running))
            running.store.activate(bo)
            try #require(await arrivals.next()).answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2)))
            await running.settled(bo)
            late.answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 1)))
            await replaced.task.value
            expectNoDifference(bo.usage?.balance?.remaining, 2)
        }
    }

    @Test func refreshReadsEveryAccountOfAProviderOnceAndTwoAtATime() async throws {
        let (calls, read) = Call<UUID, AccountUsage>.held()
        let reads = Mutex<(current: Int, peak: Int, started: [UUID])>((0, 0, []))
        let usage = AccountUsage(observedAt: .testEpoch)
        @Sendable func readUsage(_ id: UUID) async throws -> AccountUsage {
            reads.withLock { reads in reads = (reads.current + 1, max(reads.peak, reads.current + 1), reads.started + [id]) }
            defer { reads.withLock { $0.current -= 1 } }
            return try await read(id)
        }
        try await Running.store((0..<8).map { index in "account-\(index)" }, readUsage: readUsage) { running in
            let refresh = Task { await running.store.checkUsage(of: .claude) }
            let last = await calls.prefix(8).reduce(nil as Call<UUID, AccountUsage>?) { @Sendable earlier, call in
                earlier?.answer(usage)
                return call
            }
            last?.answer(usage)
            await refresh.value
            let (current, peak, started) = reads.withLock(\.self)
            expectNoDifference([current, peak, started.count], [0, 2, 8])
            expectNoDifference(Set(started), Set(running.store.accounts.ids))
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
            try await Running.store(["ada"], active: "ada", usage: passed, clock: HeldClock(pause: pause), readUsage: readUsage) { running in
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

    @Test func unreadableLoginStopsUsageChecksUnlessItsReadWasCanceled() async throws {
        let (first, second) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        try await Running.store(["ada"], active: "ada") { running in
            defer { [first, second].forEach { $0.resolve() } }
            let ada = try running.account("ada")
            let entered = await running.client.holdActiveRead(until: first, returning: .unidentified(.keyringStorage))
            let canceled = Task { await running.store.checkUsage(of: .claude) }
            _ = await entered.wait()
            canceled.cancel()
            await canceled.value
            let repeated = await running.client.holdActiveRead(until: second, returning: .unidentified(.keyringStorage))
            let pull = Task { await running.store.checkUsage(of: .claude) }
            first.resolve()
            _ = await repeated.wait()
            #expect(running.store.canCheckUsage(ada))
            second.resolve()
            await pull.value
            #expect(!running.store.canCheckUsage(ada))
        }
    }

    @Test func openedMenuMovesTheNextReadForward() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        try await Running.store(["ada"], active: "ada", clock: HeldClock(pause: pause)) { running in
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
        try await Running.store(["ada"], active: "ada", signsInAs: "cy") { running in
            running.store.addAccount(.claude)
            let pending = try #require(running.store.signIn)
            await Running.until { running.store.signIn?.phase.is(\.connected) == true }
            running.store.dismissSignIn(pending)
            #expect(running.store.signIn?.phase.is(\.connected) == true)
            expectNoDifference(running.store.accounts.map(\.account.identity.email), ["ada", "cy"])
            expectNoDifference(running.active, "ada")
            let cy = try running.account("cy")
            let saved = await running.client.login(in: .saved(cy.id))
            expectNoDifference(saved?.identity.email, "cy")
        }
    }

    @Test func signInWithAnotherAccountIsRefusedAndLeavesTheSavedLogin() async throws {
        try await Running.store(["ada", "bo"], active: "ada", signsInAs: "cy") { running in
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
        try await Running.store(["ada", "bo"], active: "ada", refusesWrites: true, tracer: tracer) { running in
            let bo = try running.account("bo")
            running.store.activate(bo)
            await running.settled(bo)
            running.store.checkUsage(bo)
            await running.settled(bo)
            running.store.signIn(bo)
            await Running.until { running.store.signIn?.phase.is(\.refused) == true }
            await running.settled(bo)
            running.store.addAccount(.claude)
            await running.store.signIn?.run.task.value
        }
        let spans = Dictionary(grouping: tracer.finishedSpans, by: \.operationName)
        func failures(_ operation: AccountOperation) -> [Bool] { (spans[operation.rawValue] ?? []).map { span in span.status?.code == .error && !span.errors.isEmpty } }
        expectNoDifference(failures(.activate), [true])
        expectNoDifference(failures(.signIn), [true, true])
        expectNoDifference(Set(failures(.refresh)), [false])
    }

    // --- [REMOVAL]

    @Test func removalTakesTheAccountOutOfTheStoredFile() async throws {
        try await Running.store(["ada", "bo"], active: "ada") { running in
            let bo = try running.account("bo")
            running.store.remove(bo, from: bo.loginStore)
            await Running.until { running.store.accounts.count == 1 }
        }
        expectNoDifference(try Running.saved(), ["ada"])
    }

    @Test func removalConfirmedForAStoreTheAccountLeftIsRefused() async throws {
        try await Running.store(["ada", "bo"], active: "ada") { running in
            let bo = try running.account("bo")
            running.store.remove(bo, from: .active)
            #expect(bo.running == nil)
            try await running.client.write(SignedIn(identity: bo.account.identity), to: .active)
            running.store.remove(bo, from: bo.loginStore)
            await running.settled(bo)
            expectNoDifference(bo.failure?.operation, .remove)
            #expect(try #require(bo.failure).cause.is(\.activeAccountChanged))
            expectNoDifference(running.active, "bo")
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
        try await Running.run(store, through: [InMemoryClient([:], unreleasable: kept)]) { _ in await Running.until { store.phase.is(\.ready) } }
        expectNoDifference(stores.map { store in FileManager.default.fileExists(atPath: store.path(percentEncoded: false)) }, [true, false, false])
    }

    // --- [LIFECYCLE]

    private enum Reader: CaseIterable, Codable { case activation, pull, watcher }

    @Test(arguments: Reader.allCases) private func quittingSavesAccountsAndEndsAHeldReadBeforeItsProvider(reader: Reader) async throws {
        let release = Deferred<Void, Never>()
        try await Running.store(["ada", "bo"], active: "ada", shutDownWithin: .zero) { running in
            defer { release.resolve() }
            let bo = try running.account("bo")
            let entered = await running.client.holdActiveRead(until: release)
            let request = Task {
                switch reader {
                case .activation: _ = try? await running.intent(for: bo).perform()
                case .pull: await running.store.checkUsage(of: .claude)
                case .watcher: await running.client.reportChange()
                }
            }
            _ = await entered.wait()
            running.run.cancel()
            await running.run.value
            #expect(!running.client.stopped.isResolved)
            expectNoDifference(try Running.saved(), ["ada", "bo"])
            release.resolve()
            await request.value
            _ = await running.client.stopped.wait()
            let events = await running.client.events
            expectNoDifference(events, [.read, .shutdown])
            expectNoDifference(running.active, "ada")
        }
    }

    @Test func refusedNoticeIsRetriedAndADeliveredOneLeavesWhenTheMenuOpens() async throws {
        let blocked = AccountUsage(windows: [try RateLimitWindow(kind: .weekly, percent: 100, resetsAt: .testEpoch + 600, observedAt: .testEpoch)], observedAt: .testEpoch)
        let ((calls, post), (removals, removal)) = (Call<String, Void>.held(), AsyncStream<[String]>.makeStream())
        let center = NotificationDelivery.Center(
            requestAuthorization: { _ in true }, authorizationStatus: { .authorized }, add: { request in try await post(request.identifier) }, pending: { [] },
            delivered: { [("accounts.earlier", .testEpoch - 1), ("accounts.later", .distantFuture)] }, removePending: { _ in }, removeDelivered: { identifiers in removal.yield(identifiers) })
        try await Running.store(["ada"], active: "ada", usage: blocked) { running in
            let menuBar = MenuBar(store: running.store, notifications: NotificationDelivery(center: center, .init(asking: [])))
            let writer = Task { await menuBar.deliverNotices() }
            defer {
                writer.cancel()
                await writer.value
            }
            var posts = calls.makeAsyncIterator()
            let refused = try #require(await posts.next())
            refused.refuse(AccountError.keyringStorage)
            running.store.reschedule()
            let retried = try #require(await posts.next())
            expectNoDifference(retried.input, refused.input)
            retried.answer()
            running.store.menuOpened()
            try #require(await posts.next()).answer()
            let removed = await removals.first { @Sendable _ in true }
            expectNoDifference(removed, ["accounts.earlier"])
        }
    }

    // --- [PERSISTENCE]

    @Test func reorderingOneProviderLeavesTheOthersInPlace() async throws {
        let accounts = try [Account.named("a"), .named("x", with: .openAI), .named("b")]
        try Running.write(accounts)
        let store = try AccountStore(state: TemporaryFolder.current.url)
        try await Running.run(store, through: []) { _ in
            await Running.until { store.phase.is(\.ready) }
            store.moveAccounts([accounts[0].id], to: .init(position: .end), in: .claude)
        }
        expectNoDifference(try Running.saved(), ["b", "x", "a"])
    }

    @Test func unreadableFileStaysAsItIsAndStopsTheStore() async throws {
        let file = try TemporaryFolder.current.url.appending(path: "accounts.json")
        try Data("{".utf8).write(to: file)
        let store = try AccountStore(state: TemporaryFolder.current.url)
        await store.run(clients: { () async throws(AccountError) in throw .keyringStorage }, conditions: AsyncStream.makeStream().stream)
        let reason = try #require(store.phase[case: \.unavailable])
        #expect(reason[case: \.file]?.is(\.decoding) == true)
        expectNoDifference(try Data(contentsOf: file), Data("{".utf8))
    }
}
