public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum EditCommit: Hashable, CaseIterable, Sendable {
    case continuously
    case atEnd
}

@MainActor struct Edit<Value> {
    let source: Binding<Value>
    let origin: Value
    private let commit: EditCommit
    private let matches: (Value, Value) -> Bool
    private var latest: Value?
    private var transaction: Transaction?

    init(of source: Binding<Value>, commit: EditCommit) where Value: Equatable {
        let value = source.wrappedValue
        (self.source, self.commit, origin, latest) = (source, commit, value, .some(value))
        matches = { first, second in Self.matches(first, second) }
    }

    var value: Value { (commit == .atEnd ? undisturbed : nil) ?? source.wrappedValue }

    private var undisturbed: Value? { latest.flatMap { accepted -> Value? in matches(source.wrappedValue, commit == .atEnd ? origin : accepted) ? .some(accepted) : nil } }

    // --- [WRITING]

    private func store(_ next: Value, transaction: Transaction?, while isCurrent: () -> Bool) -> Value? {
        source.transaction(transaction ?? source.transaction).wrappedValue = next
        let accepted = source.wrappedValue
        return isCurrent() ? .some(accepted) : nil
    }

    mutating func write(_ next: Value) { self = applying({ _ in next }, transaction: source.transaction) }

    fileprivate func applying(_ change: (Value) -> Value, transaction: Transaction, while isCurrent: () -> Bool = { true }) -> Self {
        let accepted = undisturbed
        let proposed = accepted.map(change)
        var next = self
        (next.latest, next.transaction) =
            switch (accepted, proposed, commit) {
            case (let accepted?, let value?, _) where matches(accepted, value): (.some(accepted), self.transaction)
            case (_, let value?, .atEnd): (.some(value), transaction)
            case (_, let value?, .continuously) where isCurrent(): (store(value, transaction: transaction, while: isCurrent), nil)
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
        let changed = undisturbed.flatMap { latest -> Value? in isCurrent() && !matches(latest, origin) ? .some(latest) : nil }
        let accepted: Value? =
            switch (changed, commit, reverting) {
            case (nil, _, _), (_, .atEnd, true): nil
            case (.some, .continuously, true): store(origin, transaction: nil, while: isCurrent)
            case (let latest?, .continuously, false): .some(latest)
            case (let latest?, .atEnd, false): store(latest, transaction: transaction, while: isCurrent)
            }
        return accepted.flatMap { accepted -> Value? in reverting || matches(accepted, origin) ? nil : .some(origin) }
    }
}

extension Edit where Value: Equatable {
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
    struct Hold {
        var edit: Edit<Value>
        let changed: (Bool) -> Void
        let restore: (() -> Void)?
        let register: (Value) -> Void
    }

    private(set) var revision = UUID()
    private(set) var hold: Hold?
    @ObservationIgnored private var settling: ((Bool) -> Void)?

    var isFree: Bool { hold == nil && settling == nil }

    func begin(_ open: () -> Hold) -> UUID {
        let id = UUID()
        end(revision, reserving: id, reverting: false)
        let opened = open()
        let isReserved = revision == id
        hold = isReserved ? opened : hold
        (isReserved ? opened.changed : nil)?(true)
        return id
    }

    func update(_ id: UUID?, _ change: (Edit<Value>, () -> Bool) -> Edit<Value>) {
        let isCurrent = { self.revision == id }
        let edit = isCurrent() ? (hold?.edit).map { edit in change(edit, isCurrent) } : nil
        switch edit {
        case let edit? where isCurrent(): hold?.edit = edit
        default: ()
        }
    }

    func checkpoint(_ id: UUID?) -> () -> Void {
        let checkpoint = id == revision ? hold?.edit : nil
        return { self.update(id) { edit, isCurrent in checkpoint.map { edit.restored(to: $0, while: isCurrent) } ?? edit } }
    }

    func end(_ id: UUID?, reserving next: UUID = UUID(), reverting: Bool) {
        let isHeld = id == revision
        let retired = isHeld ? hold.take() : nil
        (revision, settling) = (isHeld ? next : revision, retired?.changed ?? settling)
        let isCurrent = { self.revision == next }
        let restore = reverting ? retired?.restore : nil
        restore?()
        let original = restore == nil ? retired?.edit.end(reverting: reverting, while: isCurrent) : nil
        let register = isCurrent() ? retired?.register : nil
        original.map { register?($0) }
        let settled = isCurrent() ? settling.take() : nil
        settled?(false)
    }
}

@MainActor public struct EditSession<Value: Equatable> {
    private let read: () -> (value: Value, origin: Value?)
    private let start: () -> Self
    fileprivate let write: ((Value) -> Value, Transaction) -> Void
    private let finish: (Bool) -> Void
    fileprivate let checkpoint: () -> () -> Void
    private let generation: UUID?
    private let live: () -> UUID?
    private let transaction: Transaction

    init(
        read: @escaping () -> (value: Value, origin: Value?), start: @escaping () -> Self, write: @escaping ((Value) -> Value, Transaction) -> Void, finish: @escaping (Bool) -> Void,
        checkpoint: @escaping () -> () -> Void, generation: UUID?, revision: @escaping () -> UUID?, transaction: Transaction
    ) {
        (self.read, self.start, self.write, self.finish, self.checkpoint) = (read, start, write, finish, checkpoint)
        (self.generation, live, self.transaction) = (generation, revision, transaction)
    }

    public var value: Value { read().value }
    var origin: Value? { read().origin }
    package var revision: UUID? { live() }
    package var isActive: Bool { origin != nil && (generation == nil || generation == revision) }

    var binding: Binding<Value> { Binding(get: { @MainActor in value }, set: { @MainActor next, transaction in write({ _ in next }, transaction) }).transaction(transaction) }

    package func isCurrent(for projection: Self) -> Bool { isActive && generation != nil && projection.generation == nil && generation == projection.revision }

    package func begin() -> Self { generation == nil ? start() : self }

    package func claim() -> Self? {
        let hold = isActive ? nil : begin()
        return hold.flatMap { $0.isActive ? $0 : nil }
    }

    package func set(_ next: Value) { write({ _ in next }, transaction) }

    package func end(reverting: Bool = false) { finish(reverting) }

    // --- [PROJECTIONS]

    public func map<Part: Equatable>(_ project: @escaping (Value) -> Part, _ embed: @escaping (Part, Value) -> Value) -> EditSession<Part> {
        EditSession<Part>(
            read: {
                let (value, origin) = read()
                return (project(value), origin.map(project))
            }, start: { begin().map(project, embed) },
            write: { change, transaction in
                write(
                    { parent in
                        let part = project(parent)
                        let next = change(part)
                        return Edit.matches(next, part) ? parent : embed(next, parent)
                    }, transaction)
            }, finish: finish, checkpoint: checkpoint, generation: generation, revision: live, transaction: transaction)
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
}

@MainActor public protocol EditSource<Value> {
    associatedtype Value: Equatable
    static func edited(_ source: Self) -> Edited<Value>
}

extension EditSession: EditSource { public static func edited(_ source: Self) -> Edited<Value> { Edited(borrowing: source) } }

@propertyWrapper @MainActor public struct Edited<Value: Equatable>: DynamicProperty {
    private struct Root {
        let source: Binding<Value>
        let changed: (Bool) -> Void
        var checkpoint: (() -> () -> Void)?
    }

    private enum Destination {
        case root(Root)
        case session(EditSession<Value>)
    }

    private let destination: Destination
    @State private var owner = EditOwner<Value>()
    @Environment(\.editCommit) private var commit
    @Environment(\.undoableEdit) private var undoableEdit
    @Environment(\.undoManager) private var undoManager

    private init(_ destination: Destination) { self.destination = destination }

    public init(_ source: Binding<Value>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) { self.init(.root(Root(source: source, changed: onEditingChanged))) }

    init(nestedIn hold: EditSession<Value>) { self.init(.root(Root(source: hold.binding, changed: { _ in }, checkpoint: hold.checkpoint))) }

    fileprivate init(borrowing session: EditSession<Value>) { self.init(.session(session)) }

    public init<Source: EditSource<Value>>(_ source: Source) { self = Source.edited(source) }

    public var wrappedValue: Value {
        switch destination {
        case .root(let root): owner.hold?.edit.value ?? root.source.wrappedValue
        case .session(let session): session.value
        }
    }

    public var projectedValue: EditSession<Value> {
        switch destination {
        case .root(let root): session(over: root, generation: nil)
        case .session(let session): session
        }
    }

    public func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> Edited<Part> {
        switch destination {
        case .root(let root): Edited<Part>(.root(.init(source: root.source[dynamicMember: path], changed: root.changed, checkpoint: root.checkpoint)))
        case .session(let session): Edited<Part>(borrowing: session.part(path))
        }
    }

    private func session(over root: Root, generation: UUID?) -> EditSession<Value> {
        let (owner, source) = (owner, root.source)
        let (commit, name): (EditCommit, LocalizedStringResource?) = root.checkpoint == nil ? (commit, undoableEdit) : (.continuously, nil)
        let start: () -> EditSession<Value> = {
            let id = owner.begin {
                EditOwner.Hold(edit: Edit(of: source, commit: commit), changed: root.changed, restore: root.checkpoint?()) { [undoManager] original in
                    name.map { name in undoManager?.registerUndo(to: original, in: source, named: name) }
                }
            }
            return session(over: root, generation: id)
        }
        return EditSession(
            read: {
                let hold = owner.hold
                return (hold?.edit.value ?? source.wrappedValue, generation == nil || generation == owner.revision ? hold?.edit.origin : nil)
            }, start: start,
            write: { change, transaction in
                switch generation {
                case let id?: owner.update(id) { edit, isCurrent in edit.applying(change, transaction: transaction, while: isCurrent) }
                case nil:
                    let before = source.wrappedValue
                    let next = owner.isFree ? change(before) : before
                    let isChanged = owner.isFree && !Edit.matches(next, before) && Edit.matches(source.wrappedValue, before)
                    let hold = isChanged ? start() : nil
                    hold?.write({ current in Edit.matches(current, before) ? next : current }, transaction)
                    hold?.end()
                }
            }, finish: { reverting in owner.end(generation, reverting: reverting) }, checkpoint: { owner.checkpoint(generation) }, generation: generation, revision: { owner.revision },
            transaction: source.transaction)
    }
}

extension Edited: EditSource { public static func edited(_ source: Self) -> Self { source } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding: EditSource where Value: Equatable { @MainActor public static func edited(_ source: Self) -> Edited<Value> { Edited(source, onEditingChanged: { _ in }) } }

extension UndoManager {
    @MainActor func registerUndo<Value: Equatable>(to previous: Value, in source: Binding<Value>, named name: LocalizedStringResource) {
        registerUndo(withTarget: self) { manager in
            let before = source.wrappedValue
            source.commit(previous)
            (Edit.matches(source.wrappedValue, before) ? nil : manager)?.registerUndo(to: before, in: source, named: name)
        }
        setActionName(name)
    }
}

extension EnvironmentValues {
    @Entry public var editCommit = EditCommit.continuously
    @Entry public var undoableEdit: LocalizedStringResource?
}

extension View {
    public func editCommit(_ commit: EditCommit) -> some View { environment(\.editCommit, commit) }

    public func undoable(_ name: LocalizedStringResource?) -> some View { environment(\.undoableEdit, name) }
}
