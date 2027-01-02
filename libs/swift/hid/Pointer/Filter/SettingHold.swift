internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeldSettings<Snapshot: Equatable & Sendable>: Equatable, Sendable {
    public let original: Snapshot
    public let live: Snapshot
    public let replaced: Snapshot?
}

package struct SettingHold<Snapshot: Equatable & Sendable, Change: Equatable, Update, Failure: Error> {
    private var original: Snapshot?
    private var confirmed: Change?
    private var installed: Update?

    package init() {}

    package mutating func receive(
        _ live: Snapshot, request: (Snapshot) throws(Failure) -> Change?, intact: (Update, Snapshot) -> Bool,
        restore: (Update, Change?) throws(Failure) -> (pending: Update?, result: Result<Snapshot, Failure>)?, apply: (Change, Snapshot) throws(Failure) -> Update,
        combine: (Update, Update) throws(Failure) -> Update, confirm: (Update, Change) throws(Failure) -> Snapshot
    ) throws(Failure) -> HeldSettings<Snapshot> {
        let base = installed.flatMap { _ in original } ?? live
        let next = try request(base)
        let unchanged = next == confirmed
        switch installed {
        case let held? where next != nil && unchanged && intact(held, live): return HeldSettings(original: base, live: live, replaced: nil)
        default:
            original = base
            confirmed = nil
            let restoration = try installed.flatMap { held throws(Failure) in try restore(held, next) }
            installed = restoration.map { $0.pending } ?? installed
            let current = try restoration?.result.get() ?? live
            switch next {
            case nil: return HeldSettings(original: base, live: current, replaced: nil)
            case let next?:
                let update = try apply(next, current)
                installed = try installed.map { prior throws(Failure) in try combine(prior, update) } ?? update
                let state = try confirm(update, next)
                confirmed = next
                return HeldSettings(original: base, live: state, replaced: unchanged ? live : nil)
            }
        }
    }
}

@CasePathable private enum HoldStep<Request: Sendable>: Sendable {
    case request(Request)
    case recheck
    case finished
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncSequence where Self: Sendable, Element: Sendable, Failure == Never {
    package func held(rechecking rechecks: some AsyncSequence<Void, Never> & Sendable, releasing release: Element, applying apply: (Element) async -> Void) async {
        var latest = release
        let requests = chain(map(HoldStep.request), CollectionOfOne(HoldStep<Element>.finished).async)
        await merge(requests, rechecks.map { _ in HoldStep<Element>.recheck }).prefix { step in !step.is(\.finished) }.forEach { step in
            latest = step[case: \.request] ?? latest
            await apply(latest)
        }
        await withTaskCancellationShield { await apply(release) }
    }
}
