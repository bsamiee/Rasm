public import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Observation
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class ApplicationGroupMonitor<Group: Hashable & Sendable> {
    public enum Activity: Equatable, Sendable {
        case application
        case systemService
        case helper
        case otherSession
        case loginItem
        case stopped
    }

    private let groups: [Group]
    private let identifiers: [Group: Set<String>]
    private var membership: [String: ApplicationProcesses] = [:]
    private var jobs: [String: Set<LaunchdJob>] = [:]
    private var initial: Set<Group>?
    private var seen: Set<Group> = []
    public private(set) var failures: [HostingError] = []

    public init<Identifiers: Sequence<String>>(_ groups: [Group], identifiers: (Group) -> Identifiers) {
        self.groups = groups
        self.identifiers = Dictionary(groups.map { ($0, Set(identifiers($0))) }, uniquingKeysWith: { $0.union($1) })
    }

    public var items: [Group] { groups.filter { seen.contains($0) || !jobs(of: $0).isEmpty } }
    public var competing: [Group] { items.filter { running($0) || !jobs(of: $0).isEmpty } }
    public var arrivals: [Group] { items.filter { running($0) && initial?.contains($0) == false } }

    public func activity(of group: Group) -> (state: Activity, managed: Bool, applications: ApplicationProcesses?) {
        let members = processes(of: group)
        let system = !members.system.isEmpty
        let managed = system || !jobs(of: group).isEmpty
        let roles: [(Activity, Bool)] = [
            (.application, !members.applications.isEmpty), (.systemService, system), (.helper, !members.helpers.isEmpty), (.otherSession, !members.others.isEmpty), (.loginItem, managed)
        ]
        let state = roles.first(where: { $0.1 })?.0 ?? .stopped
        return (state, managed, state == .application ? members : nil)
    }

    public func running(_ group: Group) -> Bool { !processes(of: group).all.isEmpty }
    public func jobs(of group: Group) -> Set<LaunchdJob> { Set(identifiers[group, default: []].flatMap { jobs[$0] ?? [] }) }

    public func processes(of group: Group) -> ApplicationProcesses { identifiers[group, default: []].compactMap { membership[$0] }.reduce(ApplicationProcesses()) { $0.union($1) } }

    public func run(in scope: ProcessInstance.Scope = .all, refreshingOn events: some AsyncSequence<Void, Never> & Sendable, onFailure: @MainActor (any Error) -> Void) async {
        let targets = Set(identifiers.values.joined())
        let refreshes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { refreshes.continuation.finish() }
        async let _: Void = refreshJobs(targets, on: events, forwarding: refreshes.continuation, onFailure: onFailure)
        await ApplicationProcesses.follow(targets, in: scope, refreshingOn: refreshes.stream) { result in
            switch result {
            case .success(let processes):
                self.membership = processes
                let active = Set(self.groups.filter(self.running))
                self.initial = self.initial ?? active
                self.seen.formUnion(active)
            case .failure(let error): onFailure(error)
            }
        }
    }

    private func refreshJobs(
        _ targets: Set<String>, on events: some AsyncSequence<Void, Never> & Sendable, forwarding refreshes: AsyncStream<Void>.Continuation, onFailure: @MainActor (any Error) -> Void
    ) async {
        await chain(CollectionOfOne(()).async, events).prefix { _ in !Task.isCancelled }.forEach { _ in
            refreshes.yield(())
            do throws(HostingError) {
                let result = try await LaunchdJob.enabled(launching: targets)
                jobs = result.jobs
                failures = result.failures
            } catch where error.isCancellation { return } catch { onFailure(error) }
        }
    }
}
