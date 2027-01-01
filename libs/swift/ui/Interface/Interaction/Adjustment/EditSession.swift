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

@MainActor private final class EditClaim {
    let owner: any EditLifetime
    let id: UUID

    init(owner: any EditLifetime, id: UUID) { (self.owner, self.id) = (owner, id) }
    @discardableResult func end(reverting: Bool) -> Bool { owner.end(id, reverting: reverting).accepted }
    isolated deinit { end(reverting: true) }
}

@MainActor public struct EditSession<Value: Equatable> {
    fileprivate let owner: any EditLifetime
    fileprivate let read: (EditReading) -> Value
    fileprivate let start: (EditPolicy) -> UUID
    fileprivate let write: (UUID?, EditPolicy, (Value) -> Value, Transaction) -> Void
    fileprivate let transaction: Transaction
    fileprivate var policy: EditPolicy
    fileprivate var claimOwner: EditClaim?

    public var value: Value { read(.value) }
    public var origin: Value? { isActive ? .some(read(.origin)) : nil }
    public var isEditing: Bool { isActive && policy.activity?.wrappedValue != false }
    public var isActive: Bool { matchesOwner && owner.isHeld }
    var isUndisturbed: Bool { isActive && owner.isUndisturbed }
    package var revision: UUID? { owner.revision }
    private var matchesOwner: Bool { claimOwner == nil || claimOwner?.id == revision }

    public var binding: Binding<Value> {
        Binding(get: { @MainActor in value }, set: { @MainActor next, transaction in write(claimOwner?.id, policy, { _ in next }, transaction) }).transaction(transaction)
    }

    public consuming func editing<ID: Equatable>(_ active: Binding<ID?>, as id: ID) -> Self {
        policy.activity = Binding(get: { @MainActor in active.wrappedValue == id }, set: { @MainActor in active.wrappedValue = $0 ? id : nil })
        return self
    }

    public func map<Part: Equatable>(_ project: @escaping (Value) -> Part, _ embed: @escaping (Part, Value) -> Value) -> EditSession<Part> {
        EditSession<Part>(
            owner: owner, read: { [read] in project(read($0)) }, start: start,
            write: { [write] id, policy, change, transaction in write(id, policy, { parent in embed(change(project(parent)), parent) }, transaction) }, transaction: transaction, policy: policy,
            claimOwner: claimOwner)
    }

    public func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> EditSession<Part> {
        map(
            { $0[keyPath: path] },
            { part, current in
                var next = current
                next[keyPath: path] = part
                return next
            })
    }

    public func isCurrent(for projection: Self) -> Bool { owner === projection.owner && claimOwner != nil && projection.claimOwner == nil && isActive }

    package consuming func begin() -> Self {
        claimOwner = claimOwner ?? EditClaim(owner: owner, id: start(policy))
        return self
    }

    public func claim() -> Self? {
        let hold = claimOwner == nil && owner.isFree ? begin() : nil
        return hold?.isActive == true ? hold : nil
    }

    public func set(_ next: Value) { write(claimOwner?.id, policy, { _ in next }, transaction) }
    @discardableResult public func end(reverting: Bool = false) -> Bool { claimOwner?.end(reverting: reverting) == true }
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
                case nil where owner.isFree: owner.commit(change, to: source, transaction: transaction) { start(policy) }
                case nil: break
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

    private enum Destination: DynamicProperty {
        case root(Root)
        case session(EditSession<Value>)
    }

    private var destination: Destination

    @Environment(\.specifiedCommit) private var commit
    @Environment(\.specifiedUndo) private var undoableEdit
    @Environment(\.undoManager) private var undoManager

    public init(_ source: Binding<Value>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) { self.init(.root(Root(source: source, changed: { onEditingChanged($0) }))) }
    public init<Source: EditSource<Value>>(_ source: Source) { self = Source.edited(source) }
    init(nestedIn hold: EditSession<Value>) { self.init(.root(Root(source: hold.binding, changed: { _ in }, checkpoint: { hold.owner.checkpoint(hold.claimOwner?.id) }))) }
    fileprivate init(borrowing session: EditSession<Value>) { self.init(.session(session)) }
    private init(_ destination: Destination) { self.destination = destination }

    public var wrappedValue: Value {
        switch destination {
        case .root(let root): root.owner.hold?.edit.value ?? root.source.wrappedValue
        case .session(let session): session.value
        }
    }

    public var projectedValue: EditSession<Value> {
        var session =
            switch destination {
            case .root(let root): EditSession(root.source, owner: root.owner, changed: root.changed, checkpoint: root.checkpoint)
            case .session(let session): session
            }
        session.policy.commit = commit ?? session.policy.commit
        session.policy.undo = undoableEdit.map { EditUndo(name: $0.name, target: $0.target ?? session.policy.undo?.target) } ?? session.policy.undo
        session.policy.manager = undoManager ?? session.policy.manager
        return session
    }

    public func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> Edited<Part> {
        switch destination {
        case .root(let root): Edited<Part>(.root(.init(source: root.source[dynamicMember: path], changed: root.changed, checkpoint: root.checkpoint)))
        case .session(let session): Edited<Part>(borrowing: session.part(path))
        }
    }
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
        default: nil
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
            default: (nil, nil)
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
            undo =
                switch (policy.manager, policy.undo?.name) {
                case (let manager?, let name?) where restore == nil: (manager, name, policy.undo?.target)
                default: nil
                }
        }

        func register(_ original: Value) where Value: Equatable {
            switch undo {
            case let undo?: undo.manager.registerUndo(to: original, in: edit.source, named: undo.name, on: undo.target)
            case nil: ()
            }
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
        default: break
        }
        return id
    }

    func update(_ id: UUID, _ change: (Edit<Value>, () -> Bool) -> Edit<Value>) {
        switch hold {
        case let hold? where id == revision:
            hold.version &+= 1
            let version = hold.version
            let isCurrent = { self.hold === hold && hold.version == version }
            let edit = change(hold.edit, isCurrent)
            (isCurrent() ? hold : nil)?.edit = edit
        default: break
        }
    }

    func checkpoint(_ id: UUID?) -> () -> Void {
        switch (id, hold?.edit) {
        case (let id?, let checkpoint?) where id == revision: { self.update(id) { edit, isCurrent in edit.restored(to: checkpoint, while: isCurrent) } }
        default: {}
        }
    }

    func commit(_ change: (Value) -> Value, to source: Binding<Value>, transaction: Transaction, begin: () -> UUID) {
        let reservation = revision
        let before = source.wrappedValue
        let next = revision == reservation ? change(before) : before
        switch next {
        case _ where !Edit.matches(next, before) && Edit.matches(source.wrappedValue, before) && revision == reservation:
            let id = begin()
            update(id) { edit, isCurrent in edit.applying({ Edit.matches($0, before) ? next : $0 }, transaction: transaction, while: isCurrent) }
            end(id, reverting: false)
        default: break
        }
    }

    @discardableResult func end(_ id: UUID, reverting: Bool) -> (revision: UUID, accepted: Bool) {
        switch id {
        case revision:
            let next = UUID()
            let retired = hold.take()
            (revision, settling) = (next, retired ?? settling)
            retired?.interruptions = []
            let restore = reverting ? retired?.restore : nil
            restore?()
            let original = restore == nil ? retired?.edit.end(reverting: reverting, while: { self.revision == next }) : nil
            let accepted = !reverting && (original != nil || retired?.edit.isUnchanged == true) && revision == next
            switch original {
            case let original? where revision == next: retired?.register(original)
            default: break
            }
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
    @MainActor public func registerUndo<Value: Equatable>(to previous: Value, in source: Binding<Value>, named name: LocalizedStringResource, on target: AnyObject? = nil) {
        registerUndo(withTarget: target ?? self) { [weak self] target in
            let before = source.wrappedValue
            source.commit(previous)
            switch source.wrappedValue {
            case let accepted where !Edit.matches(accepted, before): self?.registerUndo(to: before, in: source, named: name, on: target)
            default: ()
            }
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
