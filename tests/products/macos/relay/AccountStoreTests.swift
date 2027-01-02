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
internal import Privacy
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
    enum Event: Sendable { case cancelled, read, write, shutdown }

    nonisolated static let provider = Provider.claude

    var remembered: SignedIn?
    let first = Deferred<Event, Never>()
    let stopped = Deferred<Void, Never>()
    private(set) var events: [Event] = []
    private var logins: [LoginStore: SignedIn]
    private let signsInAs: AccountIdentity?
    private let refusesWrites: Bool
    private let unreleasable: UUID?
    private let changes = AsyncStream<Void>.makeStream()
    private var heldRead: (@Sendable () async -> StoredLogin<SignedIn>?)?
    private let readUsage: @Sendable (UUID) async throws -> AccountUsage

    init(
        _ accounts: [Account] = [], active: Account? = nil, signsInAs: AccountIdentity? = nil, refusesWrites: Bool = false, unreleasable: UUID? = nil,
        readUsage: @escaping @Sendable (UUID) async throws -> AccountUsage = { _ in AccountUsage(observedAt: .testEpoch) }
    ) {
        (self.signsInAs, self.refusesWrites, self.unreleasable, self.readUsage) = (signsInAs, refusesWrites, unreleasable, readUsage)
        logins = Dictionary(uniqueKeysWithValues: accounts.map { (LoginStore.saved($0.id), SignedIn(identity: $0.identity)) })
        logins[.active] = active.map { SignedIn(identity: $0.identity, renewed: .testEpoch) }
    }

    func login(in store: LoginStore) -> SignedIn? { logins[store] }

    func read(_ store: LoginStore) async -> StoredLogin<SignedIn> {
        defer { events.append(.read) }
        let held = store == .active ? heldRead.take() : nil
        return await held?() ?? logins[store].map(StoredLogin.held) ?? .ended(.missing, of: nil)
    }

    func holdActiveRead(until release: Deferred<Void, Never>, returning answer: StoredLogin<SignedIn>? = nil) -> Deferred<Void, Never> {
        let entered = Deferred<Void, Never>()
        events = []
        heldRead = { [first] in
            await withTaskCancellationHandler {
                entered.resolve()
                _ = await release.wait()
            } onCancel: {
                first.resolve(.cancelled)
            }
            first.resolve(.read)
            return answer
        }
        return entered
    }

    func reportChange() { changes.continuation.yield() }

    func write(_ login: SignedIn, to store: LoginStore) throws(AccountError) {
        events.append(.write)
        try AccountError.require(store != .active || !refusesWrites, .keyringStorage)
        logins[store] = login
    }

    func releaseStore(id: UUID) throws(AccountError) {
        try AccountError.require(id != unreleasable, .keyringStorage)
        logins[.saved(id)] = nil
    }

    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [changes.stream.mapError { failure -> any Error in failure }] }

    func authenticate(id: UUID, as _: AccountIdentity?) throws(AccountError) { logins[.saved(id)] = SignedIn(identity: try AccountError.require(signsInAs, or: .keyringStorage), renewed: .testEpoch) }

    func endLogin(of _: Account, in store: LoginStore) { logins[store] = nil }

    func shutdown() {
        first.resolve(.shutdown)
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
        active: String? = nil, saved: [String] = [], usage: AccountUsage = AccountUsage(observedAt: .testEpoch), signsInAs: String? = nil, refusesWrites: Bool = false,
        tracer: any Tracer = NoOpTracer(), clock: some Clock<Duration> = HeldClock.stopped, shutDownWithin limit: Duration = .seconds(5),
        readUsage: @escaping @Sendable (UUID) async throws -> AccountUsage = { _ in AccountUsage(observedAt: .testEpoch) }, _ body: (Running) async throws -> Void
    ) async throws {
        let current = try active.map { try Account($0) }
        let accounts = try [current].compactMap(\.self) + saved.map { try Account($0) }
        let client = try InMemoryClient(accounts, active: current, signsInAs: signsInAs.map { try AccountIdentity(email: $0) }, refusesWrites: refusesWrites, readUsage: readUsage)
        let start = clock.now
        let store = try load(accounts, usage: usage, tracer: tracer) { .testEpoch + start.duration(to: clock.now) / .seconds(1) }
        let conditions = AsyncStream<RefreshSchedule.Conditions>.makeStream()
        try await run(store, through: [client], conditions: conditions.stream, clock: clock, shutDownWithin: limit) { run in
            try await body(Running(store: store, client: client, run: run, conditions: conditions.continuation))
        }
    }

    static func run(
        _ store: AccountStore, through clients: [InMemoryClient], conditions: AsyncStream<RefreshSchedule.Conditions> = AsyncStream.makeStream().stream,
        clock: some Clock<Duration> = HeldClock.stopped, shutDownWithin limit: Duration = .seconds(5), _ body: (Task<Void, Never>) async throws -> Void = { _ in }
    ) async throws {
        let run = Task { await store.run(clients: { clients }, conditions: conditions, clock: clock, shutDownWithin: limit) }
        defer {
            run.cancel()
            await run.value
        }
        try #require(await Observations { store.phase.is(\.ready) }.contains(true))
        try await body(run)
    }

    static func load(_ accounts: [Account], usage: AccountUsage? = nil, tracer: any Tracer = NoOpTracer(), now: @escaping () -> Date = { .testEpoch }) throws -> AccountStore {
        let state = try TemporaryFolder.current.url
        try JSONEncoder().encode(["records": accounts.map { AccountRecord(account: $0, usage: usage) }]).write(to: state.appending(path: "accounts.json"))
        return AccountStore(state: state, tracer: tracer, now: now)
    }

    static func starting(with email: String, _ request: @escaping @MainActor (AccountStore, Account) async throws -> Void) async throws {
        let account = try Account(email)
        let store = try load([account])
        let client = InMemoryClient([account])
        let response = Task.immediate { try await request(store, account) }
        defer {
            response.cancel()
            _ = await response.result
        }
        try await run(store, through: [client]) { _ in try await response.value }
    }

    static func saved() throws -> [String?] { try AccountStore(state: TemporaryFolder.current.url, now: { .testEpoch }).accounts.map(\.account.identity.email) }

    static func responses(for account: Account, _ actions: NotificationDelivery.Response.Action...) -> AsyncStream<NotificationDelivery.Response> {
        let info = ["account": account.id.uuidString, "provider": account.provider.rawValue]
        return AsyncStream { response in
            actions.forEach { action in response.yield(.init(scope: "reset", category: "switch", information: info, action: action)) }
            response.finish()
        }
    }

    func account(_ email: String) throws -> AccountModel { try #require(store.accounts.first { model in model.account.identity.email == email }) }

    func intent(for model: AccountModel) -> SwitchAccountIntent {
        let intent = SwitchAccountIntent()
        (intent.account, intent.store) = (AccountEntity(model, at: .testEpoch), store)
        return intent
    }

    var active: String? { store.accounts.first(where: \.isActive)?.account.identity.email }

    func signIn(menuIsOpen: Bool, starting begin: () -> Void, completed: (SignInAttempt) throws -> UUID) async throws -> UUID {
        let menu = MenuBar(store: store)
        let (before, after): (MenuBar?, MenuBar?) = menuIsOpen ? (menu, nil) : (nil, menu)
        #expect(store.signInNotices == nil)
        before?.menuOpened()
        begin()
        let attempt = try #require(store.signIn)
        await attempt.run.task.value
        let account = try completed(attempt)
        expectNoDifference(store.signInNotices?.map(\.account), menuIsOpen ? [] : [account])
        after?.menuOpened()
        expectNoDifference(store.signInNotices, [])
        return account
    }

    func settled(_ model: AccountModel, sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        try #require(await Observations { model.running == nil }.contains(true), sourceLocation: sourceLocation)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct AccountStoreTests {

    // --- [SWITCHES]

    @Test(arguments: [false, true]) func switchSavesTheOutgoingLoginAndEndsWithTheAccountOrItsReason(refused: Bool) async throws {
        try await Running.store(active: "ada", saved: ["bo"], refusesWrites: refused) { running in
            let (ada, bo) = try (running.account("ada"), running.account("bo"))
            let switched = await Result { () async throws(AccountError) in try await running.store.switchAccount(to: bo.id) }
            expectNoDifference(switched[case: \.failure]?.cause.is(\.keyringStorage), refused ? true : nil)
            expectNoDifference(switched[case: \.success]?.id, refused ? nil : bo.id)
            expectNoDifference(bo.failure?.operation, refused ? .activate : nil)
            expectNoDifference(running.active, refused ? "ada" : "bo")
            let (active, outgoing) = (await running.client.login(in: .active), await running.client.login(in: .saved(ada.id)))
            expectNoDifference(active?.identity.email, running.active)
            expectNoDifference(outgoing?.renewed, .testEpoch)
            let missing = await #expect(throws: AccountError.self) { try await running.store.switchAccount(to: UUID()) }
            #expect(missing?.is(\.accountEntryMissing) == true)
        }
    }

    @Test func switchAskedWhileRelayStartsWaitsForItsAccounts() async throws {
        try await Running.starting(with: "bo") { store, account in
            #expect(store.resetNotices == nil)
            #expect(store.signInNotices == nil)
            let isActive = try await store.switchAccount(to: account.id).isActive
            #expect(isActive)
        }
    }

    @Test func bufferedSwitchAndOpenWaitForStartupInOrder() async throws {
        try await Running.starting(with: "bo") { store, account in
            let responses = Running.responses(for: account, .chosen("switch"), .opened)
            var opened: [Provider?] = []
            await MenuBar(store: store).answer(responses) { provider in
                #expect(store.accounts[id: account.id]?.isActive == true)
                opened.append(provider)
            }
            expectNoDifference(opened, [.claude])
        }
    }

    @Test func canceledIntentLeavesAHeldProviderAtOnceAndTheNextSwitchFollows() async throws {
        let release = Deferred<Void, Never>()
        try await Running.store(active: "ada", saved: ["bo"]) { running in
            defer { release.resolve() }
            let bo = try running.account("bo")
            let entered = await running.client.holdActiveRead(until: release)
            let intent = Task { await #expect(throws: AccountError.self) { try await running.intent(for: bo).perform() } }
            try await entered.value()
            let next = Task.immediate { try await running.store.switchAccount(to: bo.id).isActive }
            intent.cancel()
            let refusal = await intent.value
            expectNoDifference(refusal?.isCancellation, true)
            #expect(try await running.client.first.value() == .cancelled)
            expectNoDifference(running.active, "ada")
            release.resolve()
            #expect(try await next.value)
        }
    }

    @Test(arguments: [false, true]) func notificationOpensTheMenuWhenPressedOrWhenItsSwitchIsRefused(refused: Bool) async throws {
        try await Running.store(active: "ada", saved: ["bo"], refusesWrites: refused) { running in
            let responses = try Running.responses(for: running.account("bo").account, .chosen("switch"), .dismissed, .opened)
            var shown: [Provider?] = []
            await MenuBar(store: running.store).answer(responses) { provider in shown.append(provider) }
            expectNoDifference(shown, refused ? [.claude, .claude] : [.claude])
            expectNoDifference(running.active, refused ? "ada" : "bo")
        }
    }

    // --- [USAGE]

    @Test func requestedUsageIsTheReadingOrItsReasonAndNeverZero() async throws {
        let (calls, readUsage) = Call<UUID, AccountUsage>.held()
        let window = try RateLimitWindow(40)
        try await Running.store(active: "ada", readUsage: readUsage) { running in
            let id = try running.account("ada").id
            func requested(_ answer: (Call<UUID, AccountUsage>) -> Void) async throws -> Result<Double, AccountError> {
                async let used = Result { () async throws(AccountError) in try await running.store.readUse(of: id) }
                answer(try await calls.requireFirst())
                return await used
            }
            let used = try await requested { call in call.answer(AccountUsage(windows: [window], observedAt: .testEpoch)) }
            expectNoDifference(try used.get(), 0.4)
            let canceled = try await requested { call in call.refuse(CancellationError()) }
            expectNoDifference(canceled[case: \.failure]?.isCancellation, true)
            let unmetered = try await requested { call in call.answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2))) }
            #expect(unmetered[case: \.failure]?.is(\.usageUnavailable) == true)
        }
    }

    @Test func readingThatArrivesAfterItsOperationWasReplacedIsDropped() async throws {
        let (calls, reply) = Call<UUID, AccountUsage>.held()
        @Sendable func readUsage(_ id: UUID) async throws -> AccountUsage { try await withTaskCancellationShield { try await reply(id) } }
        try await Running.store(active: "ada", saved: ["bo"], readUsage: readUsage) { running in
            let bo = try running.account("bo")
            var arrivals = calls.makeAsyncIterator()
            running.store.checkUsage(bo)
            let (late, replaced) = (try await arrivals.requireNext(), try #require(bo.running))
            running.store.activate(bo)
            try await arrivals.requireNext().answer(AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2)))
            try await running.settled(bo)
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
            reads.withLock { reads in
                reads.current += 1
                reads.peak = max(reads.peak, reads.current)
                reads.started.append(id)
            }
            defer { reads.withLock { $0.current -= 1 } }
            return try await read(id)
        }
        let emails = (0..<8).map { index in "account-\(index)" }
        try await Running.store(saved: emails, readUsage: readUsage) { running in
            async let refresh: Void = running.store.checkUsage(of: .claude)
            let last = await calls.prefix(emails.count).reduce(nil as Call<UUID, AccountUsage>?) { @Sendable earlier, call in
                earlier?.answer(usage)
                return call
            }
            last?.answer(usage)
            await refresh
            let (current, peak, started) = reads.withLock(\.self)
            expectNoDifference([current, peak, started.count], [0, 2, emails.count])
            expectNoDifference(Set(started), Set(running.store.accounts.ids))
        }
    }

    @Test func failedReadAndPassedResetRestBeforeTheNextAttempt() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (requests, request) = Call<UUID, AccountUsage>.held()
        let observedAt = Date.testEpoch - 100
        let passed = AccountUsage(windows: [try .init(40, resetsIn: 50, observedAt: observedAt)], observedAt: observedAt)
        try await confirmation { read in
            @Sendable func readUsage(_ id: UUID) async throws -> AccountUsage {
                read()
                return try await request(id)
            }
            try await Running.store(active: "ada", usage: passed, clock: HeldClock(pause: pause), readUsage: readUsage) { running in
                var waits = pauses.makeAsyncIterator()
                running.conditions.yield(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
                let attempt = try await requests.requireFirst()
                let pending = try await waits.requireNext()
                defer { extendLifetime(pending) }
                attempt.refuse(AccountError.usageUnavailable(.claude))
                let rest = try await waits.requireNext()
                expectNoDifference(rest.input, .seconds(180))
            }
        }
    }

    @Test(arguments: [false, true]) func unreadableLoginStopsUsageChecksUnlessItsReadWasCanceled(cancelled: Bool) async throws {
        let release = Deferred<Void, Never>()
        try await Running.store(active: "ada") { running in
            let ada = try running.account("ada")
            #expect(running.store.canCheckUsage(ada))
            let entered = await running.client.holdActiveRead(until: release, returning: .unidentified(.keyringStorage))
            let pull = Task { await running.store.checkUsage(of: .claude) }
            defer {
                release.resolve()
                await pull.value
            }
            try await entered.value()
            (cancelled ? pull : nil)?.cancel()
            let beforeRelease = cancelled ? try await running.client.first.value() : running.client.first.result?.get()
            expectNoDifference(beforeRelease, cancelled ? .cancelled : nil)
            release.resolve()
            await pull.value
            #expect(try await running.client.first.value() == (cancelled ? .cancelled : .read))
            #expect(running.store.phase.is(\.ready))
            expectNoDifference(running.store.canCheckUsage(ada), cancelled)
        }
    }

    @Test func openedMenuMovesTheNextReadForward() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        try await Running.store(active: "ada", clock: HeldClock(pause: pause)) { running in
            running.conditions.yield(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
            var waits = pauses.makeAsyncIterator()
            let rest = try await waits.requireNext()
            defer { extendLifetime(rest) }
            expectNoDifference(rest.input, .seconds(1_800))
            MenuBar(store: running.store).menuOpened()
            let next = try await waits.requireNext()
            defer { extendLifetime(next) }
            expectNoDifference(next.input, .seconds(180))
            running.store.menuClosed()
            let closed = try await waits.requireNext()
            expectNoDifference(closed.input, .seconds(300))
        }
    }

    // --- [SIGN_IN]

    @Test(arguments: [false, true]) func newSignInAddsOneAccountAndReleasesNoSavedLogin(menuIsOpen: Bool) async throws {
        try await Running.store(active: "ada", signsInAs: "cy") { running in
            let id = try await running.signIn(menuIsOpen: menuIsOpen, starting: { running.store.addAccount(.claude) }) { pending in
                running.store.dismissSignIn(pending)
                expectNoDifference(running.store.signIn?.phase[case: \.connected], pending.id)
                expectNoDifference(running.store.accounts.map(\.account.identity.email), ["ada", "cy"])
                expectNoDifference(running.active, "ada")
                return try running.account("cy").id
            }
            running.store.menuClosed()
            #expect(running.store.signIn == nil)
            let saved = await running.client.login(in: .saved(id))
            expectNoDifference(saved?.identity.email, "cy")
        }
    }

    @Test(arguments: [false, true]) func signInWithAnotherAccountIsRefusedAndLeavesTheSavedLogin(menuIsOpen: Bool) async throws {
        try await Running.store(active: "ada", saved: ["bo"], signsInAs: "cy") { running in
            let bo = try running.account("bo")
            let id = try await running.signIn(menuIsOpen: menuIsOpen, starting: { running.store.signIn(bo) }) { _ in
                expectNoDifference(running.store.signIn?.phase[case: \.refused]?[case: \.signedInToOtherAccount], "cy")
                return bo.id
            }
            #expect(running.store.signIn?.phase.is(\.refused) == true)
            running.store.menuClosed()
            #expect(running.store.signIn?.phase.is(\.refused) == true)
            running.store.dismissSignIn(try #require(running.store.signIn))
            #expect(running.store.signIn == nil)
            let saved = await running.client.login(in: .saved(id))
            expectNoDifference(saved?.identity.email, "bo")
            #expect(saved?.renewed == nil)
            expectNoDifference(running.store.accounts.count, 2)
        }
    }

    @Test func signingInAgainKeepsTheSelectionAndWaitsForFreshUsage() async throws {
        let (calls, read) = Call<UUID, AccountUsage>.held()
        let previous = AccountUsage(observedAt: .testEpoch, signInExpiresAt: .testEpoch + 60)
        try await Running.store(active: "ada", saved: ["bo"], usage: previous, signsInAs: "bo", readUsage: read) { running in
            let bo = try running.account("bo")
            let ids = running.store.accounts.ids
            bo.switchFailure = FailureRecord(operation: .activate, cause: .keyringStorage, after: nil)
            bo.lastFailure = FailureRecord(operation: .refresh, cause: .usageUnavailable(.claude), after: nil)
            running.store.signIn(bo)
            let pending = try #require(running.store.signIn)
            await pending.run.task.value
            let refresh = try #require(bo.refresh)
            let request = try await calls.requireFirst()
            expectNoDifference(request.input, bo.id)
            expectNoDifference(running.store.accounts.ids, ids)
            expectNoDifference(running.active, "ada")
            #expect(running.store.signIn == nil)
            expectNoDifference(running.store.signInNotices, [])
            #expect(bo.failure == nil)
            #expect(bo.usage?.signInExpiresAt == nil)
            #expect(bo.usageIsStale)
            let saved = await running.client.login(in: .saved(bo.id))
            expectNoDifference(saved?.renewed, .testEpoch)
            let current = AccountUsage(observedAt: .testEpoch, balance: .init(remaining: 2))
            request.answer(current)
            await refresh.task.value
            expectNoDifference(bo.currentUsage(at: .testEpoch), current)
        }
    }

    // --- [TRACES]

    @Test func failedOperationsEndTheirSpansWithTheirErrors() async throws {
        let tracer = InMemoryTracer()
        try await Running.store(active: "ada", saved: ["bo"], refusesWrites: true, tracer: tracer) { running in
            let bo = try running.account("bo")
            running.store.activate(bo)
            try await running.settled(bo)
            running.store.checkUsage(bo)
            try await running.settled(bo)
            running.store.signIn(bo)
            await running.store.signIn?.run.task.value
            #expect(running.store.signIn?.phase.is(\.refused) == true)
            try await running.settled(bo)
            running.store.addAccount(.claude)
            await running.store.signIn?.run.task.value
        }
        let spans = Dictionary(grouping: tracer.finishedSpans, by: \.operationName)
        func failures(_ operation: AccountOperation) -> [Bool] { (spans[operation.rawValue] ?? []).map { span in span.status?.code == .error && !span.errors.isEmpty } }
        expectNoDifference(failures(.activate), [true])
        expectNoDifference(failures(.signIn), [true, true])
        expectNoDifference(failures(.refresh), [false])
    }

    // --- [REMOVAL]

    @Test func removalTakesTheAccountOutOfTheStoredFile() async throws {
        try await Running.store(active: "ada", saved: ["bo"]) { running in
            let bo = try running.account("bo")
            running.store.remove(bo, from: bo.loginStore)
            try #require(await Observations { running.store.accounts.count == 1 }.contains(true))
        }
        expectNoDifference(try Running.saved(), ["ada"])
    }

    @Test func removalConfirmedForAStoreTheAccountLeftIsRefused() async throws {
        try await Running.store(active: "ada", saved: ["bo"]) { running in
            let bo = try running.account("bo")
            running.store.remove(bo, from: .active)
            #expect(bo.running == nil)
            try await running.client.write(SignedIn(identity: bo.account.identity), to: .active)
            running.store.remove(bo, from: bo.loginStore)
            try await running.settled(bo)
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
        try stores.forEach { try $0.createDirectory() }
        let store = AccountStore(state: folder, now: { .testEpoch })
        try await Running.run(store, through: [InMemoryClient(unreleasable: kept)])
        expectNoDifference(try stores.map { try $0.status() != nil }, [true, false, false])
    }

    // --- [LIFECYCLE]

    private enum Reader: CaseIterable, Codable { case activation, pull, watcher }

    @Test(arguments: Reader.allCases) private func quittingSavesAccountsAndEndsAHeldReadBeforeItsProvider(reader: Reader) async throws {
        let release = Deferred<Void, Never>()
        try await Running.store(active: "ada", saved: ["bo"], shutDownWithin: .zero) { running in
            let bo = try running.account("bo")
            #expect(running.store.canCheckUsage(bo))
            let entered = await running.client.holdActiveRead(until: release, returning: reader == .pull ? .unidentified(.keyringStorage) : nil)
            let request = Task {
                await AccountError.failure { () async throws(AccountError) in
                    switch reader {
                    case .activation: _ = try await running.intent(for: bo).perform()
                    case .pull: await running.store.checkUsage(of: .claude)
                    case .watcher: await running.client.reportChange()
                    }
                }
            }
            defer {
                release.resolve()
                _ = await request.value
            }
            try await entered.value()
            let queued = Task.immediate { await running.store.checkUsage(of: .claude) }
            let responses = Running.responses(for: bo.account, .chosen("switch"), .opened)
            let answering = Task.immediate { await MenuBar(store: running.store).answer(responses) { _ in Issue.record("A queued response opened the menu during shutdown") } }
            running.run.cancel()
            await running.run.value
            #expect(running.store.phase.is(\.stopping))
            #expect(!running.client.stopped.isResolved)
            let first = reader == .pull ? running.client.first.result?.get() : try await running.client.first.value()
            expectNoDifference(first, reader == .pull ? nil : .cancelled)
            await answering.value
            expectNoDifference(try Running.saved(), ["ada", "bo"])
            release.resolve()
            let failure = await request.value
            expectNoDifference(failure?.isCancellation, reader == .activation ? true : nil)
            await queued.value
            try await running.client.stopped.value()
            let events = await running.client.events
            expectNoDifference(events, [.read, .shutdown])
            expectNoDifference(running.active, "ada")
            let active = await running.client.login(in: .active)
            expectNoDifference(active?.identity.email, "ada")
        }
    }

    @Test func repeatedOpeningsWithdrawDeliveredNoticesAndLeaveTheFutureResetAlone() async throws {
        let blocked = AccountUsage(windows: [try .init(100, resetsIn: 600)], observedAt: .testEpoch)
        let clock = HeldClock.stopped
        let requests = Recorded<String>()
        let accepted = Recorded<String>()
        let (posts, post) = Call<String, Void>.held()
        let (removals, removal) = AsyncStream<[String]>.makeStream()
        let withdrawn = Deferred<[String], Never>()
        let delivered: [NotificationDelivery.Notice] = [
            .init("reset.earlier", scope: "reset", date: .testEpoch + 60), .init("reset.now", scope: "reset", date: .testEpoch + 61), .init("reset.later", scope: "reset", date: .testEpoch + 62),
            .init("sign-in.seen", scope: "sign-in", date: .testEpoch)
        ]
        let center = NotificationDelivery.Center(
            delivery: { Permission.Delivery(authorization: .authorized, alert: .enabled, sound: .enabled, badge: .enabled, center: .enabled) },
            add: { request in
                requests.append(request.identifier)
                try #require(requests.elements.count <= 2, "Unchanged reset was posted again")
                try await post(request.identifier)
                accepted.append(request.identifier)
            }, pending: { accepted.elements.map { identifier in .init(identifier, scope: "reset") } }, delivered: { delivered }, removePending: { identifiers in withdrawn.resolve(identifiers) },
            removeDelivered: { identifiers in removal.yield(identifiers) })
        try await Running.store(active: "ada", usage: blocked, clock: clock) { running in
            let menuBar = MenuBar(store: running.store, notifications: NotificationDelivery(center: center))
            let writer = Task { await menuBar.deliverNotices() }
            defer {
                writer.cancel()
                await writer.value
            }
            var submissions = posts.makeAsyncIterator()
            let refused = try await submissions.requireNext()
            #expect(refused.input.hasPrefix("reset"))
            refused.refuse(AccountError.keyringStorage)
            clock.advance(by: .seconds(60))
            running.store.reschedule()
            let retried = try await submissions.requireNext()
            expectNoDifference(retried.input, refused.input)
            menuBar.menuOpened()
            running.store.menuClosed()
            clock.advance(by: .seconds(1))
            menuBar.menuOpened()
            retried.answer()
            let removed = await Array(removals.prefix(4))
            expectNoDifference(removed.filter { $0.first == "reset.earlier" }, [["reset.earlier"], ["reset.earlier", "reset.now"]])
            expectNoDifference(removed.filter { $0.first == "sign-in.seen" }, [["sign-in.seen"], ["sign-in.seen"]])
            #expect(!withdrawn.isResolved)
            let now = running.store.now()
            let window = try RateLimitWindow(kind: .weekly, percent: 30, resetsAt: .testEpoch + 600, observedAt: now)
            try running.account("ada").recordUsage(AccountUsage(windows: [window], observedAt: now), at: now)
            running.store.reschedule()
            let pending = try await withdrawn.value()
            expectNoDifference(pending, [refused.input])
            expectNoDifference(requests.elements, [refused.input, refused.input])
            expectNoDifference(accepted.elements, [refused.input])
        }
    }

    // --- [PERSISTENCE]

    @Test func reorderingOneProviderLeavesTheOthersInPlace() async throws {
        let accounts = try [Account("a"), .init("x", provider: .openAI), .init("b"), .init("c")]
        let state = try TemporaryFolder.current.url
        let url = state.appending(path: "accounts.json")
        let records = try JSONValue(encoding: accounts.map { AccountRecord(account: $0) })
        try JSONEncoder().encode(["records": records, "other": .bool(true)]).write(to: url)
        let store = AccountStore(state: state, now: { .testEpoch })
        try await Running.run(store, through: []) { _ in
            store.moveAccounts([accounts[0].id, accounts[1].id], to: .init(position: .end), in: .claude)
            store.moveAccounts([accounts[0].id], to: .init(position: .before(accounts[1].id)), in: .claude)
            store.moveAccounts([accounts[0].id], to: .init(position: .before(accounts[0].id)), in: .claude)
            expectNoDifference(store.accounts.map(\.id), accounts.map(\.id))
            store.moveAccounts([accounts[3].id, accounts[2].id], to: .init(position: .before(accounts[0].id)), in: .claude)
            expectNoDifference(store.accounts.map(\.account.identity.email), ["b", "x", "c", "a"])
            store.moveAccounts([accounts[2].id], to: .init(position: .end), in: .claude)
        }
        expectNoDifference(try Running.saved(), ["c", "x", "a", "b"])
        expectNoDifference(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))["other"], .bool(true))
    }

    @Test func unreadableFileStaysAsItIsAndStopsTheStore() async throws {
        let state = try TemporaryFolder.current.url
        let file = state.appending(path: "accounts.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: file)
        let store = AccountStore(state: state, now: { .testEpoch })
        await store.run(clients: { () async throws(AccountError) in throw .keyringStorage }, conditions: AsyncStream.makeStream().stream, clock: HeldClock.stopped)
        let reason = try #require(store.phase[case: \.unavailable])
        #expect(reason[case: \.file]?.is(\.decoding) == true)
        expectNoDifference(try Data(contentsOf: file), damaged)
    }
}
