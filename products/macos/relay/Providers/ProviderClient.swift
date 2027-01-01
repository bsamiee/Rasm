internal import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import JSONRPC
internal import Logging
internal import Processes
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated protocol ProviderLogin: Sendable {
    var identity: AccountIdentity { get }
    var renewed: Date? { get }
}

nonisolated extension ProviderLogin { func belongs(to account: Account) -> Bool { identity.isSameAccount(as: account.identity) } }

nonisolated enum LoginStore: Hashable, Sendable {
    case active
    case saved(UUID)

    func resolve<Value>(active: @autoclosure () -> Value, saved: (UUID) -> Value) -> Value {
        switch self {
        case .active: active()
        case .saved(let id): saved(id)
        }
    }
}

nonisolated struct ActiveLogin: Sendable {
    let identity: AccountIdentity
    let signIn: SignInCause?
    let isNew: Bool
}

@CasePathable @dynamicMemberLookup nonisolated enum StoredLogin<Login: ProviderLogin>: Sendable {
    case held(Login)
    case unidentified(AccountError)
    case ended(SignInCause, of: AccountIdentity?)

    var identity: AccountIdentity? {
        switch self {
        case .held(let login): login.identity
        case .ended(_, let identity): identity
        case .unidentified: nil
        }
    }

    func active(after previous: Login?) -> ActiveLogin? {
        switch self {
        case .held(let login): ActiveLogin(identity: login.identity, signIn: nil, isNew: login.renewed != previous?.renewed || previous?.identity.isSameAccount(as: login.identity) != true)
        case .ended(let cause, let identity?): ActiveLogin(identity: identity, signIn: cause, isNew: false)
        case .ended(_, nil), .unidentified: nil
        }
    }

    func identified() throws(AccountError) -> Self {
        switch self {
        case .held, .ended: self
        case .unidentified(let error): throw error
        }
    }

    func login(of account: Account, in store: LoginStore) throws(AccountError) -> Login {
        switch (self, store) {
        case (.held(let login), _) where login.belongs(to: account): login
        case (.unidentified(let error), _): throw error
        case (.ended(let cause, let named?), .active) where named.isSameAccount(as: account.identity): throw AccountError.signInRequired(account.provider, cause)
        case (.held, .active), (.ended, .active): throw AccountError.activeAccountChanged(account.provider)
        case (.ended(let cause, _), .saved): throw AccountError.signInRequired(account.provider, cause)
        case (.held, .saved): throw AccountError.signInRequired(account.provider, .otherAccount)
        }
    }
}

nonisolated struct ProviderTool: Sendable {
    static let signInLimit: Duration = .seconds(300)

    private let provider: Provider
    let executable: Executable
    private let environment: [Environment.Key: String]
    private let grace: Duration

    init(_ provider: Provider, _ executable: Executable, environment: [Environment.Key: String], withholding prefixes: [String] = [], shutDownWithin grace: Duration = .seconds(2)) {
        (self.provider, self.executable, self.grace) = (provider, executable, grace)
        self.environment = prefixes.isEmpty ? environment : environment.filter { key, _ in !prefixes.contains(where: key.rawValue.hasPrefix) }
    }

    func resolvedExecutable() async throws(AccountError) -> FilePath {
        do throws(SubprocessError) { return try await executable.resolveExecutablePath(in: .custom(environment)) } catch { throw AccountError(provider, child: .subprocess(error)) }
    }

    func resolved(at path: FilePath) -> Self { Self(provider, .path(path), environment: environment, shutDownWithin: grace) }

    @discardableResult func run<Output: OutputProtocol>(
        _ arguments: Arguments, _ variables: [Environment.Key: String?] = [:], in directory: URL? = nil, within limit: Duration = .seconds(30), output: Output, input: some InputProtocol = .none
    ) async throws(AccountError) -> Output.OutputType {
        do throws(ProcessError) { return try await configuration(arguments, variables, in: directory).output(output, input: input, within: limit) } catch { throw AccountError(provider, child: error) }
    }

    func connection(
        _ arguments: Arguments, _ variables: [Environment.Key: String?] = [:], in directory: URL? = nil, dialect: Dialect = .standard, options: Connection<AccountError>.Options = .init(),
        standardError report: @escaping @Sendable (String) -> Void = { _ in }
    ) -> Connection<AccountError> {
        Connection(to: .process(configuration(arguments, variables, in: directory), standardError: report), dialect: dialect, options: options, failure: connectionFailure)
    }

    func connectionFailure(_ failure: JSONRPCError) -> AccountError {
        let mapped = failure.errors.map { cause in
            switch cause {
            case .process(let error): AccountError(provider, child: .subprocess(error))
            case .exited(let status, let standardError): AccountError(provider, child: .exit(executable, status, standardError: standardError))
            default: AccountError(cause)
            }
        }
        return AccountError(mapped) ?? AccountError(failure)
    }

    private func configuration(_ arguments: Arguments, _ variables: [Environment.Key: String?], in directory: URL?) -> Configuration {
        Configuration(
            executable: executable, arguments: arguments, environment: .custom(environment).updating(variables), workingDirectory: directory.flatMap { directory in FilePath(directory) },
            platformOptions: .session(shutDownWithin: grace))
    }
}

protocol ProviderClient: Actor {
    associatedtype Login: ProviderLogin

    nonisolated static var provider: Provider { get }
    var remembered: Login? { get set }

    func read(_ store: LoginStore) async throws(AccountError) -> StoredLogin<Login>
    func write(_ login: Login, to store: LoginStore) async throws(AccountError)
    func locking<Value: Sendable>(_ stores: [LoginStore], _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value
    func releaseStore(id: UUID) async throws(AccountError)
    func reconcile(_ accounts: [Account], movedFrom previous: URL?) async -> Bool
    func activeLoginChanges() async throws(AccountError) -> [any AsyncSequence<Void, any Error> & Sendable]

    func authenticate(id: UUID, as expected: AccountIdentity?) async throws(AccountError)
    func endLogin(of account: Account, in store: LoginStore) async throws(AccountError)
    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage)

    func checkSwitch() async throws(AccountError)
    func switchConditionChanges() async -> [any AsyncSequence<Void, any Error> & Sendable]
    func pausingServices<Value: Sendable>(_ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value
    func shutdown() async
}

extension ProviderClient {
    nonisolated var provider: Provider { Self.provider }

    // --- [DEFAULTS]

    func locking<Value: Sendable>(_: [LoginStore], _ work: @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value { try await work() }
    func releaseStore(id _: UUID) throws(AccountError) {}
    func reconcile(_: [Account], movedFrom _: URL?) -> Bool { true }
    func checkSwitch() throws(AccountError) {}
    func switchConditionChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [] }
    func pausingServices<Value: Sendable>(_ work: @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value { try await work() }
    func shutdown() {}

    // --- [ACTIVE_ACCOUNT]

    func activeLogin(replacing previous: Account?, _ accept: @MainActor @Sendable (ActiveLogin?) throws(AccountError) -> Void) async throws(AccountError) {
        let stored = try await read(.active).identified()
        try AccountError.checkCancellation()
        let last = remembered
        switch (previous, last) {
        case (let account?, let login?) where login.belongs(to: account) && stored.identity?.isSameAccount(as: account.identity) != true:
            let store = LoginStore.saved(account.id)
            let kept = try await locking([store]) { () async throws(AccountError) in
                try await withTaskCancellationShield { () async throws(AccountError) in try await self.keepNewer(login, in: store) }
            }
            Logger(label: String(reflecting: Self.self)).notice(kept ? "saved login replaced outside Relay" : "kept saved login after an outside sign-in", metadata: account.metadata())
        default: break
        }
        try await accept(stored.active(after: last))
        remembered = stored.held
    }

    private func keepNewer(_ login: Login, in store: LoginStore) async throws(AccountError) -> Bool {
        switch (try await read(store).held?.renewed, login.renewed) {
        case (let saved?, let last) where last.map({ last in last > saved }) != true: return false
        default:
            try await write(login, to: store)
            return true
        }
    }

    // --- [SWITCHES]

    func activate(_ account: Account, outgoing previous: Account?) async throws(AccountError) -> AccountIdentity {
        let incoming = LoginStore.saved(account.id)
        let outgoing = previous.flatMap { previous in previous.id == account.id ? nil : previous }
        let login = try await locking([.active, incoming] + (outgoing.map { outgoing in [.saved(outgoing.id)] } ?? [])) { [remembered] () async throws(AccountError) in
            let stored = try await self.read(.active).identified()
            let entering: Login
            switch stored.held {
            case let current? where current.belongs(to: account): entering = current
            case let current? where outgoing.map(current.belongs(to:)) != true: throw AccountError.activeAccountChanged(Self.provider)
            case .some, nil: entering = try await self.read(incoming).login(of: account, in: incoming)
            }
            try AccountError.checkCancellation()
            return try await withTaskCancellationShield { () async throws(AccountError) in
                switch (outgoing, stored, remembered) {
                case (let outgoing?, .held(let current), _) where current.belongs(to: outgoing): try await self.write(current, to: .saved(outgoing.id))
                case (_, .ended(.ended, _), _), (_, .ended(.expired, _), _): break
                case (let outgoing?, _, let last?) where last.belongs(to: outgoing): _ = try await self.keepNewer(last, in: .saved(outgoing.id))
                default: break
                }
                switch stored.held {
                case let current? where current.belongs(to: account): break
                case .some, nil: try await self.write(entering, to: .active)
                }
                return entering
            }
        }
        remembered = login
        return login.identity
    }

    func relaunchApplications<Value: Sendable>(around work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> (value: Value, reopened: [RunningApplication]) {
        switch provider.desktopBundleIdentifier {
        case nil: return (try await pausingServices(work), [])
        case let identifier?:
            let relaunched = try await Result { () async throws(ApplicationError) in
                try await RunningApplication.relaunching(bundleIdentifier: identifier, within: .seconds(10)) { () async -> Result<Value, AccountError> in
                    await Result { () async throws(AccountError) -> Value in try await pausingServices(work) }
                }
            }.mapError { error -> AccountError in
                let failure = AccountError(error)
                return error.errors.first == .refused ? failure.replacingCause(with: .desktopRunning(Self.provider)) : failure
            }.get()
            let restored: Result<Void, AccountError> = relaunched.restorationFailure.map { failure in .failure(AccountError(failure)) } ?? .success(())
            return (try AccountError.combine(relaunched.value, restored).0, relaunched.reopened)
        }
    }

    // --- [SIGN_IN]

    func signIn(id: UUID, as expected: AccountIdentity?) async throws(AccountError) -> AccountIdentity {
        try await authenticate(id: id, as: expected)
        try AccountError.checkCancellation()
        return switch try await read(.saved(id)) {
        case .held(let login) where expected?.isSameAccount(as: login.identity) == false:
            throw AccountError.signedInToOtherAccount(Account(id: id, provider: provider, identity: login.identity).identifyingName)
        case .held(let login): login.identity
        case .ended(let cause, _): throw AccountError.signInRequired(Self.provider, cause)
        case .unidentified(let error): throw error
        }
    }

    func renew(_ account: Account, in store: LoginStore, from id: UUID) async throws(AccountError) {
        let source = LoginStore.saved(id)
        let login = try await locking([source, store]) { () async throws(AccountError) in
            let login = try await self.read(source).login(of: account, in: source)
            switch store {
            case .active where try await self.read(.active).identified().identity?.isSameAccount(as: account.identity) != true: throw AccountError.activeAccountChanged(Self.provider)
            case .active, .saved: break
            }
            try AccountError.checkCancellation()
            try await withTaskCancellationShield { () async throws(AccountError) in try await self.write(login, to: store) }
            return login
        }
        remembered = store == .active ? login : remembered
    }

    func signOut(_ account: Account, from store: LoginStore) async throws(AccountError) {
        switch (store, try await read(store).identified().identity) {
        case (_, let identity?) where identity.isSameAccount(as: account.identity): try await endLogin(of: account, in: store)
        case (.saved, nil): break
        case (.active, nil), (_, .some): throw AccountError.activeAccountChanged(account.provider)
        }
        remembered = store == .active ? nil : remembered
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension AccountUsage {
    init(_ provider: Provider, reporting windows: [RateLimitWindow], signInExpiresAt: Date? = nil, blocks: [Restriction: Bool] = [:], unlimitedSpend: UnlimitedSpend? = nil) throws(AccountError) {
        let first = try AccountError.require(windows.first, or: .usageUnavailable(provider, blocks: blocks, unlimitedSpend: unlimitedSpend))
        self.init(windows: IdentifiedArray(tightest: windows), observedAt: first.observedAt, signInExpiresAt: signInExpiresAt, blocks: blocks, unlimitedSpend: unlimitedSpend)
    }
}

nonisolated extension JSONDecoder { static let snakeCase = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase) }

nonisolated extension FileEvent {
    static func contentChanges(of file: URL) -> any AsyncSequence<Void, any Error> & Sendable { changes(of: [file]) { () throws(AccountError) in try AccountError.catching { try file.contents() } } }

    static func changes<Value: Equatable & Sendable>(
        of files: [URL], latency: Duration = .zero, to read: @escaping @Sendable () async throws(AccountError) -> Value
    ) -> any AsyncSequence<Void, any Error> & Sendable {
        values(of: files, selfEvents: .ignore, latency: latency, read).compactMap { value in value[case: \.success].map { _ in () } }.mapError { failure in failure as any Error }
    }
}
