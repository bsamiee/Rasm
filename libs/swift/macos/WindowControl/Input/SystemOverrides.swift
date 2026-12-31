internal import Algorithms
internal import Concurrency
internal import CoreGraphics
internal import CoreHID
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

struct SystemOverrides: Codable, Hashable, Sendable {
    struct SymbolicHotKey: Codable, Hashable, Sendable {
        let id: UInt32
        let wasEnabled: Bool
    }

    struct KeyMapping: Codable, Hashable, Sendable {
        enum Stage: Codable, Hashable, Sendable {
            case installing(UInt64, replacing: UInt64?)
            case submitted(UInt64)
            case restoring(UInt64)
        }

        let source: UInt64
        var stage: Stage
        let previous: [UInt64]

        fileprivate var destination: UInt64 {
            switch stage {
            case .installing(let value, _), .submitted(let value), .restoring(let value): value
            }
        }

        fileprivate func at(_ stage: Stage) -> Self { Self(source: source, stage: stage, previous: previous) }
        fileprivate func isRestored(to live: [UInt64]) -> Bool { stage == .restoring(destination) && live == previous }

        fileprivate func submitted(isConfirmed: Bool) -> Self? {
            switch stage {
            case .restoring: isConfirmed ? nil : self
            case .installing, .submitted: at(.submitted(destination))
            }
        }
    }

    var boot: UUID?
    var symbolicHotKeys: [SymbolicHotKey] = []
    var keyMappings: [KeyMapping] = []

    fileprivate var isEmpty: Bool { symbolicHotKeys.isEmpty && keyMappings.isEmpty }
}

@MainActor final class SystemOverrideJournal {
    private let store: (file: JSONFile<SystemOverrides>, path: FilePath, boot: UUID)?
    private let recovery: (executable: FilePath, arguments: [String])?
    private let logger = Logger()
    private var newest: SystemOverrides
    private var persisted: SystemOverrides
    private var exitCommand: ExitCommand?

    init(at path: FilePath?, boot: UUID?, recovery: (executable: FilePath, arguments: [String])?) {
        store = boot.flatMap { boot in path.map { path in (JSONFile(path.url), path, boot) } }
        self.recovery = recovery
        (newest, persisted) = (SystemOverrides(boot: boot), SystemOverrides(boot: boot))
    }

    func pending() throws(WindowControlError) -> SystemOverrides {
        try refresh()
        let retry = newest == persisted ? nil : write
        try retry?(newest, false)
        try arm(!newest.isEmpty)?.raise()
        return newest
    }

    func record<Entry: Equatable>(_ field: WritableKeyPath<SystemOverrides, [Entry]>, as entries: [Entry], isIntent: Bool = false) throws(WindowControlError) {
        var next = newest
        next[keyPath: field] = entries
        let commit = next == newest ? nil : write
        try commit?(next, isIntent)
    }

    private func refresh() throws(WindowControlError) {
        let current =
            try store.map { store throws(WindowControlError) in
                do throws(FileError) { return try store.file.read().flatMap { saved in saved.boot == store.boot ? saved : nil } ?? SystemOverrides(boot: store.boot) } catch {
                    throw WindowControlError.statePersistenceFailed(path: store.path, cause: error as NSError).adding([arm(true)])
                }
            } ?? persisted
        newest.symbolicHotKeys = newest.symbolicHotKeys == persisted.symbolicHotKeys ? current.symbolicHotKeys : newest.symbolicHotKeys
        newest.keyMappings = newest.keyMappings == persisted.keyMappings ? current.keyMappings : newest.keyMappings
        persisted = current
    }

    private func write(_ next: SystemOverrides, isIntent: Bool) throws(WindowControlError) {
        let refusal = WindowControlError.failure { () throws(WindowControlError) in
            let committed = try store.flatMap { store throws(WindowControlError) in try WindowControlError.replacing(store.path) { () throws(FileError) in try store.file.write(next) } }
            persisted = next
            switch committed {
            case let diagnostic?: logger.warning("\(diagnostic.localizedDescription)")
            case nil: ()
            }
        }
        newest = isIntent && refusal != nil ? newest : next
        try WindowControlError([refusal, arm(persisted != newest || !newest.isEmpty)])?.raise()
    }

    private func arm(_ isNeeded: Bool) -> WindowControlError? {
        do throws(Errno) {
            switch (isNeeded, exitCommand == nil) {
            case (true, true): exitCommand = try recovery.map { command throws(Errno) in try ExitCommand(command.executable, arguments: command.arguments) }
            case (false, false): try exitCommand.take()?.cancel()
            case (true, false), (false, true): return nil
            }
            return nil
        } catch { return WindowControlError(error) }
    }
}

@MainActor struct SymbolicHotKeyReservation {
    let client: HotKeyClient
    let journal: SystemOverrideJournal

    func claiming<Value>(_ desired: Set<UInt32>, _ install: (_ isRewritten: Bool) throws(WindowControlError) -> Value) throws(WindowControlError) -> Value {
        let saved = try journal.pending().symbolicHotKeys.keyed(by: \.id)
        let captured = try desired.union(saved.keys).sorted().map { id throws(WindowControlError) in try SystemOverrides.SymbolicHotKey(id: id, wasEnabled: client.isSymbolicHotKeyEnabled(id)) }
        let provisional = captured.map { current in saved[current.id] ?? current }
        let edits = zip(captured, provisional).map { current, original in (current: current, enabled: !desired.contains(original.id) && original.wasEnabled) }.filter { current, enabled in
            enabled != current.wasEnabled
        }
        var attempted: [SystemOverrides.SymbolicHotKey] = []
        do throws(WindowControlError) {
            try journal.record(\.symbolicHotKeys, as: provisional, isIntent: true)
            try edits.forEach { current, enabled throws(WindowControlError) in
                try WindowControlError.checkCancellation()
                attempted.append(current)
                try set(current.id, enabled: enabled)
            }
            try journal.record(\.symbolicHotKeys, as: provisional.filter { entry in desired.contains(entry.id) })
            return try install(!attempted.isEmpty)
        } catch {
            let failed = withTaskCancellationShield { attempted.compactMap(revert) }
            let retained = provisional.filter { entry in saved[entry.id] != nil || failed.contains { refused, _ in refused.id == entry.id } }
            throw error.adding(failed.map(\.1) + [recording(retained)])
        }
    }

    func restore() -> (restored: [UInt32], failures: [WindowControlError]) {
        do throws(WindowControlError) {
            let prior = try journal.pending().symbolicHotKeys.sorted(using: KeyPathComparator(\.id))
            let failed = prior.compactMap(revert)
            let restored = prior.map(\.id).filter { id in !failed.contains { refused, _ in refused.id == id } }
            return (restored, failed.map(\.1) + [recording(failed.map(\.0))].compactMap(\.self))
        } catch { return ([], [error]) }
    }

    private func recording(_ entries: [SystemOverrides.SymbolicHotKey]) -> WindowControlError? {
        WindowControlError.failure { () throws(WindowControlError) in try journal.record(\.symbolicHotKeys, as: entries) }
    }

    private func set(_ id: UInt32, enabled: Bool) throws(WindowControlError) {
        try client.setSymbolicHotKey(id, enabled)
        try WindowControlError.require(try client.isSymbolicHotKeyEnabled(id) == enabled, .graphics(GraphicsStatus(.cannotComplete)))
    }

    private func revert(_ entry: SystemOverrides.SymbolicHotKey) -> (SystemOverrides.SymbolicHotKey, WindowControlError)? {
        WindowControlError.failure { () throws(WindowControlError) in
            let set = try client.isSymbolicHotKeyEnabled(entry.id) == entry.wasEnabled ? nil : set
            try set?(entry.id, entry.wasEnabled)
        }.map { failure in (entry, failure) }
    }
}

@MainActor final class HyperKeyController {
    private enum Standing: Equatable {
        case expected([UInt64])
        case displaced
    }

    private struct Assessment {
        let owned: SystemOverrides.KeyMapping?
        let intent: SystemOverrides.KeyMapping?
        let standing: Standing?
        let isDisplaced: Bool
        private let live: [UInt64]

        init(of source: UInt64, claimed: SystemOverrides.KeyMapping?, reading live: [UInt64], installing destination: UInt64?, after known: Standing?) {
            let unsettled = claimed.flatMap { claim in claim.isRestored(to: live) ? nil : claim }
            let isLost = unsettled.map { claim in live != [claim.destination] } == true
            let owned = isLost ? nil : unsettled
            let held = isLost ? Standing.displaced : claimed.map { claim in Standing.expected(claim.previous) } ?? known
            let isRefused: Bool =
                switch (destination, owned, held) {
                case (_?, nil, .displaced?): true
                case (_?, nil, .expected(let values)?): values != live
                case (nil, _, _), (_?, _?, _), (_?, nil, nil): false
                }
            (self.live, self.owned) = (live, owned)
            isDisplaced = isLost || isRefused && held != .displaced
            standing = isRefused ? .displaced : held ?? destination.map { _ in Standing.expected(live) }
            intent =
                switch (destination, owned) {
                case _ where isRefused: nil
                case (let destination?, _) where live == [destination]: owned?.at(.submitted(destination))
                case (let destination?, let claim) where claim?.previous != [destination]:
                    SystemOverrides.KeyMapping(source: source, stage: .installing(destination, replacing: claim?.destination), previous: claim?.previous ?? live)
                case (_, let claim): claim.map { claim in claim.at(.restoring(claim.destination)) }
                }
        }

        func change() throws(KeyboardError) -> (HIDUsage, UserKeyMappings.Change)? {
            let written: (source: UInt64, replacement: [UInt64])? = intent.flatMap { entry in
                switch entry.stage {
                case .installing(let destination, _): (entry.source, [destination])
                case .restoring: (entry.source, entry.previous)
                case .submitted: nil
                }
            }
            return try written.map { source, replacement throws(KeyboardError) -> (HIDUsage, UserKeyMappings.Change) in
                try (Self.usage(source), UserKeyMappings.Change(expected: live.map(Self.usage), replacement: replacement.map(Self.usage)))
            }
        }

        static func usage(_ value: UInt64) throws(KeyboardError) -> HIDUsage { try KeyboardError.require(HIDUsage(mapping: value), or: .malformedMapping(nil)) }
    }

    private struct Edit {
        let sources: [Assessment]
        let changes: [HIDUsage: UserKeyMappings.Change]
        let allowingUnset: Bool
        let hasReadings: Bool
        let standing: [UInt64: Standing]

        var isDisplaced: Bool { sources.contains(where: \.isDisplaced) }
        var intent: [SystemOverrides.KeyMapping] { sources.compactMap(\.intent) }

        func retained(after refusal: KeyboardError?) -> [SystemOverrides.KeyMapping] {
            wasSubmitted(despite: refusal) ? intent.compactMap { entry in entry.submitted(isConfirmed: refusal == nil) } : changes.isEmpty ? intent : sources.compactMap(\.owned)
        }

        func wasSubmitted(despite refusal: KeyboardError?) -> Bool {
            switch refusal {
            case nil: !changes.isEmpty
            case .mappingReadback(let previous, _)?: changes.allSatisfy { source, change in previous[source] == change.expected }
            case .some: false
            }
        }
    }

    private let client: HotKeyClient
    private let journal: SystemOverrideJournal
    private var policy: HyperKeyPolicy?
    private var standing: [UInt64: Standing] = [:]
    private var hasReadings = false
    private var isServicePresent = true

    init(client: HotKeyClient, journal: SystemOverrideJournal) { (self.client, self.journal) = (client, journal) }

    func setServicePresent(_ isPresent: Bool) throws(WindowControlError) -> Bool {
        let wasPresent = exchange(&isServicePresent, with: isPresent)
        switch (wasPresent, isPresent) {
        case (true, false):
            (hasReadings, standing) = (false, [:])
            try journal.record(\.keyMappings, as: [])
            return true
        case (_, _): return false
        }
    }

    func restore() -> WindowControlError? { withTaskCancellationShield { WindowControlError.failure { () throws(WindowControlError) in _ = try remap(policy, onConsole: false) } } }

    func remap(_ desired: HyperKeyPolicy?, onConsole: Bool, unwinding: Bool = false, compensating: Bool = false, whileCurrent isCurrent: () -> Bool = { true }) throws(WindowControlError) -> Bool {
        func interruption() -> WindowControlError? { Task.isCancelled ? .cancelled : isCurrent() ? nil : .keyLayout(.mappingUnavailable) }
        try interruption()?.raise()
        let claims = try journal.pending().keyMappings
        let edit = try WindowControlError.catching { try self.edit(toward: desired, onConsole: onConsole, compensating: compensating, claims: claims) }
        try journal.record(\.keyMappings, as: edit.intent, isIntent: !edit.changes.isEmpty)
        let refusal = KeyboardError.failure { () throws(KeyboardError) in try submit(edit, whileCurrent: isCurrent) }
        let unrecorded = WindowControlError.failure { () throws(WindowControlError) in try journal.record(\.keyMappings, as: edit.retained(after: refusal)) }
        let ending = interruption()
        let cause: WindowControlError? =
            switch (refusal, ending) {
            case (nil, _), (.mappingUnavailable?, _?): nil
            case (let refusal?, _): .keyLayout(refusal)
            }
        let accepted = refusal == nil && ending == nil || edit.wasSubmitted(despite: refusal)
        (hasReadings, standing) = accepted ? (edit.hasReadings, edit.standing) : (hasReadings, standing)
        switch WindowControlError([cause, ending, unrecorded]) {
        case nil:
            policy = desired
            return edit.isDisplaced || !edit.changes.isEmpty
        case let failure? where unwinding && edit.wasSubmitted(despite: refusal):
            throw failure.adding([
                withTaskCancellationShield { WindowControlError.failure { () throws(WindowControlError) in _ = try remap(policy, onConsole: onConsole, compensating: true, whileCurrent: isCurrent) } }
            ])
        case let failure?: throw failure
        }
    }

    private func submit(_ edit: Edit, whileCurrent isCurrent: () -> Bool) throws(KeyboardError) {
        let replace = edit.changes.isEmpty ? nil : client.replaceKeyMappings
        try replace?(edit.changes, edit.allowingUnset) { () throws(KeyboardError) in try KeyboardError.require(!Task.isCancelled && isCurrent(), .mappingUnavailable) }
    }

    private func edit(toward desired: HyperKeyPolicy?, onConsole: Bool, compensating: Bool, claims: [SystemOverrides.KeyMapping]) throws(KeyboardError) -> Edit {
        let target = try desired.map { policy throws(KeyboardError) in (source: try policy.source.mapping, destination: try policy.destination.mapping) }
        let active = onConsole && isServicePresent ? target : nil
        let sources = OrderedSet(claims.map(\.source) + [active?.source].compactMap(\.self))
        let property = try sources.isEmpty ? [:] : client.keyMappings(Set(sources.map(Assessment.usage)))
        let allowingUnset = property == nil && !hasReadings && claims.isEmpty && !compensating
        let readings: [HIDUsage: [HIDUsage]]? = allowingUnset ? [:] : property
        let observed = try KeyboardError.require(readings, or: .mappingUnavailable)
        let live = Dictionary(
            uniqueKeysWithValues: try observed.map { source, destinations throws(KeyboardError) -> (UInt64, [UInt64]) in
                (try source.mapping, try destinations.map { destination throws(KeyboardError) in try destination.mapping })
            })
        let known = compensating || desired == policy ? standing : standing.filter { source, _ in source != target?.source }
        let claimed = claims.keyed(by: \.source)
        let assessed = sources.map { source in
            Assessment(of: source, claimed: claimed[source], reading: live[source, default: []], installing: source == active?.source ? active?.destination : nil, after: known[source])
        }
        let changes = try assessed.map { assessment throws(KeyboardError) -> (HIDUsage, UserKeyMappings.Change)? in try assessment.change() }
        let next = known.merging(zip(sources, assessed).compactMap { source, assessment in assessment.standing.map { standing in (source, standing) } }) { _, latest in latest }
        return Edit(
            sources: assessed, changes: Dictionary(uniqueKeysWithValues: changes.compactMap(\.self)), allowingUnset: allowingUnset, hasReadings: hasReadings || property != nil && !sources.isEmpty,
            standing: next)
    }
}
