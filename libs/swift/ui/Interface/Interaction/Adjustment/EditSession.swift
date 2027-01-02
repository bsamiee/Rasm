public import CasePathsCore
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public protocol EditSource<Value> {
    associatedtype Value: Equatable
    static func edited(_ source: Self) -> Edited<Value>
}

public enum EditCommit: Hashable, CaseIterable, Sendable {
    case continuously
    case atEnd
}

private struct EditUndo {
    var name: LocalizedStringResource?
    var target: AnyObject?
}

private enum EditReading { case value, origin }

@MainActor private struct EditPolicy {
    var commit: EditCommit
    var undo: EditUndo?
    var manager: UndoManager?
    var activity: Binding<Bool>?
}

@MainActor private protocol EditLifetime: AnyObject {
    var revision: UUID { get }
    var isHeld: Bool { get }
    var isFree: Bool { get }
    var isUndisturbed: Bool { get }
    func checkpoint(_ id: UUID?) -> () -> Void
    @discardableResult func end(_ id: UUID, reverting: Bool) -> (revision: UUID, accepted: Bool)
}

@MainActor private final class EditLease {
    let owner: any EditLifetime
    let id: UUID

    init(owner: any EditLifetime, id: UUID) { (self.owner, self.id) = (owner, id) }
    @discardableResult func end(reverting: Bool) -> Bool { owner.end(id, reverting: reverting).accepted }
    isolated deinit { end(reverting: true) }
}

@MainActor private struct EditInheritance<Value> {
    let isInherited: () -> Bool
    let baseline: () -> Value
    let restore: (UUID?, EditPolicy, Transaction) -> Void
}

@MainActor public struct EditSession<Value: Equatable> {
    fileprivate let owner: any EditLifetime
    fileprivate let read: (EditReading) -> Value
    fileprivate let start: (EditPolicy) -> UUID
    fileprivate let write: (UUID?, EditPolicy, (Value) -> Value, Transaction) -> Void
    fileprivate let transaction: Transaction
    fileprivate var policy: EditPolicy
    fileprivate var lease: EditLease?
    fileprivate var inheritance: EditInheritance<Value>?

    public var value: Value { read(.value) }
    public var origin: Value? { isActive ? .some(read(.origin)) : nil }
    public var isEditing: Bool { isActive && policy.activity?.wrappedValue != false }
    public var isActive: Bool { matchesOwner && owner.isHeld }
    public var isInherited: Bool { inheritance?.isInherited() == true }
    public var baseline: Value? { inheritance?.baseline() }
    var isUndisturbed: Bool { isActive && owner.isUndisturbed }
    package var revision: UUID? { owner.revision }
    private var matchesOwner: Bool { lease == nil || lease?.id == revision }

    public var binding: Binding<Value> { Binding(get: { @MainActor in value }, set: { @MainActor next, transaction in write(lease?.id, policy, { _ in next }, transaction) }).transaction(transaction) }

    public consuming func editing<ID: Equatable>(_ active: Binding<ID?>, as id: ID) -> Self {
        policy.activity = Binding(get: { @MainActor in active.wrappedValue == id }, set: { @MainActor in active.wrappedValue = $0 ? id : nil })
        return self
    }

    // --- [PROJECTIONS]

    public func map<Part: Equatable>(
        _ project: @escaping (Value) -> Part, _ embed: @escaping (Part, Value) -> Value, restoring: ((_ baseline: Value, _ current: Value) -> Value)? = nil
    ) -> EditSession<Part> {
        projecting(project, applying: { parent, change in embed(change(project(parent)), parent) }, restoring: restoring.map { restore in { original, current in restore(original, current) } })
    }

    public func map<Part: Equatable, Failure: Error>(
        _ project: @escaping (Value) throws(Failure) -> Part, _ embed: @escaping (Part, Value) throws(Failure) -> Value,
        restoring: ((_ baseline: Value, _ current: Value) throws(Failure) -> Value)? = nil, onRefusal: @escaping (Failure) -> Void
    ) throws(Failure) -> EditSession<Part> {
        let snapshot = value
        let initial = try project(snapshot)
        func part(_ current: Value) throws(Failure) -> Part { try current == snapshot ? initial : project(current) }
        func attempt<Output>(_ operation: () throws(Failure) -> Output) -> Output? {
            do throws(Failure) { return try operation() } catch {
                onRefusal(error)
                return nil
            }
        }
        return projecting(
            { current in attempt { () throws(Failure) in try part(current) } ?? initial },
            applying: { parent, change in attempt { () throws(Failure) in try embed(change(part(parent)), parent) } ?? parent },
            restoring: restoring.map { restore in { original, current in attempt { () throws(Failure) in try restore(original, current) } } })
    }

    private func projecting<Part: Equatable>(_ project: @escaping (Value) -> Part, applying: @escaping (Value, (Part) -> Part) -> Value, restoring: ((Value, Value) -> Value?)?) -> EditSession<Part> {
        let inherited = inheritance.map { held in
            let restore = restoring.map { restore in
                { (id: UUID?, policy: EditPolicy, transaction: Transaction) in
                    let original = held.baseline()
                    switch restore(original, value) {
                    case original?: held.restore(id, policy, transaction)
                    case let next?: write(id, policy, { _ in next }, transaction)
                    case nil: return
                    }
                }
            }
            return EditInheritance<Part>(isInherited: held.isInherited, baseline: { project(held.baseline()) }, restore: restore ?? held.restore)
        }
        return EditSession<Part>(
            owner: owner, read: { [read] in project(read($0)) }, start: start,
            write: { [write] id, policy, change, transaction in write(id, policy, { parent in applying(parent, change) }, transaction) }, transaction: transaction, policy: policy, lease: lease,
            inheritance: inherited)
    }

    public func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> EditSession<Part> { part(path, includes: { _ in true }) }

    public subscript<Payload, Part: Equatable>(case path: KeyPath<Value.AllCasePaths, AnyCasePath<Value, Payload>>, _ field: WritableKeyPath<Payload, Part>) -> EditSession<Part>?
    where Value: CasePathable {
        value[dynamicMember: path].map { payload in
            let root: WritableKeyPath<Value, Payload> = \.[case: path, last: Reference(payload)]
            return part(root.appending(path: field), includes: { $0[dynamicMember: path] != nil })
        }
    }

    private func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>, includes: @escaping (Value) -> Bool) -> EditSession<Part> {
        func writing(_ part: Part, over current: Value) -> Value {
            var next = current
            next[keyPath: path] = part
            return next
        }
        return map({ $0[keyPath: path] }, writing, restoring: { baseline, current in includes(baseline) ? writing(baseline[keyPath: path], over: current) : baseline })
    }

    // --- [INHERITANCE]

    public func inheriting<Wrapped: Equatable>(_ inherited: @autoclosure @escaping () -> Wrapped) -> EditSession<Wrapped> where Value == Wrapped? {
        var session = map({ own in own ?? inherited() }, { next, _ in next })
        session.inheritance = EditInheritance(isInherited: { value == nil }, baseline: inherited, restore: { id, policy, transaction in write(id, policy, { _ in nil }, transaction) })
        return session
    }

    public func resetting(to baseline: @autoclosure @escaping () -> Value) -> Self {
        var session = self
        session.inheritance = EditInheritance(isInherited: { isInherited }, baseline: baseline, restore: { id, policy, transaction in write(id, policy, { _ in baseline() }, transaction) })
        return session
    }

    public func reset() { inheritance?.restore(lease?.id, policy, transaction) }

    // --- [OWNERSHIP]

    public func isCurrent(for projection: Self) -> Bool { owner === projection.owner && lease != nil && projection.lease == nil && isActive }

    package consuming func begin() -> Self {
        lease = lease ?? EditLease(owner: owner, id: start(policy))
        return self
    }

    @discardableResult func perform(_ action: @MainActor () -> Void, at version: UUID?, isEnabled: Bool) -> Bool {
        switch version {
        case revision where isEnabled && matchesOwner && owner.isFree:
            action()
            return true
        default: return false
        }
    }

    public func claim() -> Self? {
        let hold = lease == nil && owner.isFree ? begin() : nil
        return hold?.isActive == true ? hold : nil
    }

    public func set(_ next: Value) { write(lease?.id, policy, { _ in next }, transaction) }
    @discardableResult public func end(reverting: Bool = false) -> Bool { lease?.end(reverting: reverting) == true }
}

extension EditSession: EditSource {
    public static func edited(_ source: Self) -> Edited<Value> { Edited(borrowing: source) }

    public init(_ source: Binding<Value>, commit: EditCommit = .continuously, onEditingChanged: @escaping @MainActor (Bool) -> Void = { _ in }) {
        self.init(source, owner: EditOwner(), commit: commit, changed: onEditingChanged)
    }

    fileprivate init(_ source: Binding<Value>, owner: EditOwner<Value>, commit: EditCommit = .continuously, changed: @escaping @MainActor (Bool) -> Void, checkpoint: (() -> () -> Void)? = nil) {
        let start: (EditPolicy) -> UUID = { policy in owner.begin { EditOwner.Hold(source: source, policy: policy, changed: changed, restore: checkpoint?()) } }
        self.init(
            owner: owner, read: { reading in owner.hold.map { reading == .origin ? $0.edit.origin : $0.edit.value } ?? source.wrappedValue }, start: start,
            write: { generation, policy, change, transaction in
                switch generation {
                case let id?: owner.update(id) { edit, isCurrent in edit.applying(change, transaction: transaction, while: isCurrent) }
                case nil: owner.commit(change, to: source, transaction: transaction) { start(policy) }
                }
            }, transaction: source.transaction, policy: EditPolicy(commit: commit))
    }
}

@propertyWrapper @MainActor public struct Edited<Value: Equatable>: DynamicProperty {
    @MainActor private struct Root: DynamicProperty {
        let source: Binding<Value>
        let changed: @MainActor (Bool) -> Void
        var checkpoint: (() -> () -> Void)?
        @State var owner = EditOwner<Value>()
    }

    @MainActor private enum Destination: DynamicProperty {
        case root(Root)
        case session(EditSession<Value>)

        var session: EditSession<Value> {
            switch self {
            case .root(let root): EditSession(root.source, owner: root.owner, changed: root.changed, checkpoint: root.checkpoint)
            case .session(let session): session
            }
        }

        func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> Edited<Part> {
            switch self {
            case .root(let root): Edited<Part>(.root(.init(source: root.source[dynamicMember: path], changed: root.changed, checkpoint: root.checkpoint)))
            case .session(let session): Edited<Part>(borrowing: session.part(path))
            }
        }
    }

    private var destination: Destination

    @Environment(\.specifiedCommit) private var commit
    @Environment(\.specifiedUndo) private var undoableEdit
    @Environment(\.undoManager) private var undoManager

    public init(_ source: Binding<Value>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) { self.init(.root(Root(source: source, changed: { onEditingChanged($0) }))) }
    public init<Source: EditSource<Value>>(_ source: Source) { self = Source.edited(source) }
    init(nestedIn hold: EditSession<Value>) { self.init(.root(Root(source: hold.binding, changed: { _ in }, checkpoint: { hold.owner.checkpoint(hold.lease?.id) }))) }
    fileprivate init(borrowing session: EditSession<Value>) { self.init(.session(session)) }
    private init(_ destination: Destination) { self.destination = destination }

    public var wrappedValue: Value { destination.session.value }

    public var projectedValue: EditSession<Value> {
        var session = destination.session
        session.policy.commit = commit ?? session.policy.commit
        session.policy.undo = undoableEdit.map { EditUndo(name: $0.name, target: $0.target ?? session.policy.undo?.target) } ?? session.policy.undo
        session.policy.manager = undoManager ?? session.policy.manager
        return session
    }

    public func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> Edited<Part> { destination.part(path) }
}

@MainActor struct Edit<Value> {
    let source: Binding<Value>
    let origin: Value
    private let commit: EditCommit
    private var latest: Value?
    private var transaction: Transaction?

    init(of source: Binding<Value>, commit: EditCommit) {
        let value = source.wrappedValue
        (self.source, self.commit, origin, latest) = (source, commit, value, .some(value))
    }
}

extension Edit where Value: Equatable {
    var value: Value {
        let current = source.wrappedValue
        return commit == .atEnd && Self.matches(current, origin) ? latest ?? current : current
    }

    fileprivate var undisturbed: Value? {
        switch latest {
        case let accepted? where Self.matches(source.wrappedValue, commit == .atEnd ? origin : accepted): .some(accepted)
        case .some, nil: nil
        }
    }

    fileprivate var isUnchanged: Bool { undisturbed.map { Self.matches($0, origin) } == true }

    func applying(_ change: (Value) -> Value, transaction: Transaction, while isCurrent: () -> Bool = { true }) -> Self {
        let accepted = undisturbed
        let proposed = isCurrent() ? accepted.map(change) : nil
        var next = self
        (next.latest, next.transaction) =
            switch (accepted, proposed, commit) {
            case (let accepted?, let value?, _) where Self.matches(accepted, value): (.some(accepted), self.transaction)
            case (_, let value?, .atEnd) where isCurrent(): (.some(value), transaction)
            case (let accepted?, let value?, .continuously) where Self.matches(source.wrappedValue, accepted) && isCurrent(): (store(value, transaction: transaction, while: isCurrent), nil)
            case (_, _, .continuously), (_, _, .atEnd): (nil, nil)
            }
        return next
    }

    fileprivate func restored(to checkpoint: Self, while isCurrent: () -> Bool) -> Self {
        var next = applying({ accepted in checkpoint.latest ?? accepted }, transaction: source.transaction, while: isCurrent)
        next.transaction = next.latest == nil ? nil : checkpoint.transaction
        return next
    }

    @discardableResult func end(reverting: Bool, while isCurrent: () -> Bool = { true }) -> Value? {
        let changed = undisturbed.flatMap { latest -> Value? in isCurrent() && !Self.matches(latest, origin) ? .some(latest) : nil }
        let accepted: Value? =
            switch (changed, commit, reverting) {
            case (nil, _, _), (_, .atEnd, true): nil
            case (.some, .continuously, true): store(origin, transaction: nil, while: isCurrent)
            case (let latest?, .continuously, false): .some(latest)
            case (let latest?, .atEnd, false): store(latest, transaction: transaction, while: isCurrent)
            }
        return accepted.flatMap { accepted -> Value? in reverting || Self.matches(accepted, origin) ? nil : .some(origin) }
    }

    private func store(_ next: Value, transaction: Transaction?, while isCurrent: () -> Bool) -> Value? {
        source.transaction(transaction ?? source.transaction).wrappedValue = next
        return isCurrent() ? .some(source.wrappedValue) : nil
    }

    nonisolated static func matches(_ first: Value, _ second: Value) -> Bool {
        func sameLanes<Vector: SIMD>(_ lhs: Vector) -> Bool { (second as? Vector).map { rhs in lhs.indices.allSatisfy { Edit<Vector.Scalar>.matches(lhs[$0], rhs[$0]) } } ?? false }
        return switch first {
        case _ where first == second: true
        case let scalar as any FloatingPoint: scalar.isNaN && (second as? any FloatingPoint)?.isNaN == true
        case let vector as any SIMD: sameLanes(vector)
        default: false
        }
    }
}

@MainActor @Observable private final class EditOwner<Value> {
    @MainActor @Observable final class Hold {
        var edit: Edit<Value>
        @ObservationIgnored var activity: Binding<Bool>?
        @ObservationIgnored var interruptions: [NotificationCenter.ObservationToken] = []
        let undo: (manager: UndoManager, name: LocalizedStringResource, target: AnyObject?)?
        let changed: @MainActor (Bool) -> Void
        let restore: (() -> Void)?
        @ObservationIgnored var version: UInt = 0

        init(source: Binding<Value>, policy: EditPolicy, changed: @escaping @MainActor (Bool) -> Void, restore: (() -> Void)?) {
            edit = Edit(of: source, commit: restore == nil ? policy.commit : .continuously)
            (activity, self.changed, self.restore) = (policy.activity, changed, restore)
            undo = restore == nil ? policy.manager.flatMap { manager in policy.undo?.name.map { (manager, $0, policy.undo?.target) } } : nil
        }

        func registerUndo(from original: Value?) where Value: Equatable {
            switch undo {
            case let undo?: undo.manager.recordChange(from: original, in: edit.source, named: undo.name, on: undo.target)
            case nil: return
            }
        }

        func end(reverting: Bool, while isCurrent: () -> Bool) -> Value? where Value: Equatable {
            interruptions = []
            switch restore {
            case let restore? where reverting:
                restore()
                return nil
            case .some, nil: return edit.end(reverting: reverting, while: isCurrent)
            }
        }

        func apply(_ change: (Edit<Value>, () -> Bool) -> Edit<Value>, in owner: EditOwner<Value>, generation: UUID) where Value: Equatable {
            version &+= 1
            let stamp = version
            let next = change(edit) { owner.activeHold(for: generation, version: stamp) === self }
            owner.activeHold(for: generation, version: stamp)?.edit = next
        }
    }

    private(set) var revision = UUID()
    private(set) var hold: Hold?

    @ObservationIgnored private var settling: Hold?
}

extension EditOwner: EditLifetime where Value: Equatable {
    var isHeld: Bool { hold != nil }
    var isFree: Bool { !isHeld && settling == nil }
    var isUndisturbed: Bool { hold?.edit.undisturbed != nil }

    func begin(_ open: () -> Hold) -> UUID {
        let id = end(revision, reverting: false).revision
        let opened = revision == id ? open() : nil
        switch opened {
        case let opened? where revision == id:
            let activity = opened.activity.take()
            opened.interruptions =
                opened.undo.map { undo in
                    let center = NotificationCenter.default
                    return [
                        center.addObserver(of: undo.manager, for: .willUndoChange) { [weak self] _ in self?.end(id, reverting: true) },
                        center.addObserver(of: undo.manager, for: .willRedoChange) { [weak self] _ in self?.end(id, reverting: true) }
                    ]
                } ?? []
            hold = opened
            opened.changed(true)
            let published = revision == id ? activity : nil
            opened.activity = published
            published?.commit(true)
        case .some, nil: return id
        }
        return id
    }

    private func activeHold(for id: UUID, version: UInt? = nil) -> Hold? { hold.flatMap { held in id == revision && (version == nil || version == held.version) ? held : nil } }

    func update(_ id: UUID, _ change: (Edit<Value>, () -> Bool) -> Edit<Value>) { activeHold(for: id)?.apply(change, in: self, generation: id) }

    func checkpoint(_ id: UUID?) -> () -> Void {
        switch (id, hold?.edit) {
        case (let id?, let checkpoint?) where id == revision: { self.update(id) { edit, isCurrent in edit.restored(to: checkpoint, while: isCurrent) } }
        default: {}
        }
    }

    @discardableResult func commit(_ change: (Value) -> Value, to source: Binding<Value>, transaction: Transaction, begin: () -> UUID) -> Bool {
        let reservation = revision
        let before = source.wrappedValue
        let next = isFree && revision == reservation ? change(before) : before
        switch next {
        case _ where !Edit.matches(next, before) && Edit.matches(source.wrappedValue, before) && revision == reservation && isFree:
            let id = begin()
            update(id) { edit, isCurrent in edit.applying({ Edit.matches($0, before) ? next : $0 }, transaction: transaction, while: isCurrent) }
            return end(id, reverting: false).accepted
        default: return false
        }
    }

    @discardableResult func end(_ id: UUID, reverting: Bool) -> (revision: UUID, accepted: Bool) {
        switch id {
        case revision:
            let next = UUID()
            let retired = hold.take()
            (revision, settling) = (next, retired ?? settling)
            let original = retired?.end(reverting: reverting, while: { self.revision == next })
            let accepted = !reverting && (original != nil || retired?.edit.isUnchanged == true) && revision == next
            let current = revision == next ? retired : nil
            current?.registerUndo(from: original)
            let activity = revision == next ? settling?.activity.take() : nil
            activity?.commit(false)
            let settled = revision == next ? settling.take() : nil
            settled?.changed(false)
            return (next, accepted)
        default: return (revision, false)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding: EditSource where Value: Equatable { @MainActor public static func edited(_ source: Self) -> Edited<Value> { Edited(source, onEditingChanged: { _ in }) } }

extension UndoManager {
    @MainActor @discardableResult fileprivate func recordChange<Value: Equatable>(from previous: Value?, in source: Binding<Value>, named name: LocalizedStringResource, on target: AnyObject?) -> Bool
    {
        switch previous {
        case let previous?:
            registerUndo(to: previous, in: source, named: name, on: target)
            return true
        case nil: return false
        }
    }

    @MainActor public func registerUndo<Value: Equatable>(to previous: Value, in source: Binding<Value>, named name: LocalizedStringResource, on target: AnyObject? = nil) {
        registerUndo(withTarget: target ?? self) { [weak self] target in
            let before = source.wrappedValue
            source.commit(previous)
            self?.recordChange(from: Edit.matches(source.wrappedValue, before) ? nil : before, in: source, named: name, on: target)
        }
        setActionName(name)
    }
}

extension EnvironmentValues {
    @Entry fileprivate var specifiedCommit: EditCommit?
    @Entry fileprivate var specifiedUndo: EditUndo?

    public var editCommit: EditCommit {
        get { specifiedCommit ?? .continuously }
        set { specifiedCommit = newValue }
    }

    public var undoableEdit: LocalizedStringResource? {
        get { specifiedUndo?.name }
        set { specifiedUndo = EditUndo(name: newValue, target: specifiedUndo?.target) }
    }
}

extension View {
    public func editCommit(_ commit: EditCommit) -> some View { environment(\.editCommit, commit) }
    public func undoable(_ name: LocalizedStringResource?, on target: AnyObject? = nil) -> some View { environment(\.specifiedUndo, EditUndo(name: name, target: target)) }
}
