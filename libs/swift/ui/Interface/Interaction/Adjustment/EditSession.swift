public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum EditCommit: Hashable, CaseIterable, Sendable {
    case continuously
    case atEnd
}

@MainActor struct Edit<Value: Equatable> {
    fileprivate let source: Binding<Value>
    private let commit: EditCommit
    let origin: Value
    private var latest: Value?

    init(of source: Binding<Value>, commit: EditCommit) {
        let value = source.wrappedValue
        (self.source, self.commit) = (source, commit)
        (origin, latest) = (value, value)
    }

    static func matches(_ first: Value, _ second: Value) -> Bool {
        func sameLanes<Vector: SIMD>(_ lhs: Vector) -> Bool { (second as? Vector).map { rhs in lhs.indices.allSatisfy { Edit<Vector.Scalar>.matches(lhs[$0], rhs[$0]) } } ?? false }
        return switch first {
        case _ where first == second: true
        case let scalar as any FloatingPoint: scalar.isNaN && (second as? any FloatingPoint)?.isNaN == true
        case let vector as any SIMD: sameLanes(vector)
        default: false
        }
    }

    var value: Value { commit == .atEnd ? undisturbed ?? source.wrappedValue : source.wrappedValue }

    private var undisturbed: Value? {
        switch (commit, latest) {
        case (.atEnd, let proposed?) where Self.matches(source.wrappedValue, origin): proposed
        case (.continuously, let accepted?) where Self.matches(source.wrappedValue, accepted): accepted
        default: nil
        }
    }

    private func store(_ value: Value, replacing previous: Value) -> Value {
        (Self.matches(previous, value) ? nil : source)?.wrappedValue = value
        return source.wrappedValue
    }

    mutating func write(_ value: Value) { latest = undisturbed.map { commit == .atEnd ? value : store(value, replacing: $0) } }

    @discardableResult func end(reverting: Bool) -> Value? {
        undisturbed.flatMap { latest in
            let accepted =
                switch (commit, reverting) {
                case (.continuously, true): store(origin, replacing: latest)
                case (.continuously, false): latest
                case (.atEnd, true): origin
                case (.atEnd, false): store(latest, replacing: origin)
                }
            return reverting || Self.matches(accepted, origin) ? nil : origin
        }
    }
}

@MemberwiseInit @MainActor struct EditSession<Value: Equatable> {
    let read: () -> (value: Value, origin: Value?)
    let begin: () -> Void
    let write: (Value) -> Void
    let finish: (_ reverting: Bool) -> Void

    var value: Value { read().value }
    var origin: Value? { read().origin }
    var isActive: Bool { origin != nil }
    var binding: Binding<Value> { Binding(get: { value }, set: { next, transaction in withTransaction(transaction) { set(next) } }) }

    func end(reverting: Bool = false) { finish(reverting) }

    func set(_ next: Value) {
        let (current, origin) = read()
        switch origin {
        case .some: write(next)
        case nil where Edit.matches(next, current): break
        case nil:
            begin()
            write(next)
            finish(false)
        }
    }

    func map<Part: Equatable>(_ project: @escaping (Value) -> Part, _ embed: @escaping (Part, Value) -> Value) -> EditSession<Part> {
        EditSession<Part>(
            read: {
                let (value, origin) = read()
                return (project(value), origin.map(project))
            }, begin: begin, write: { write(embed($0, value)) }, finish: finish)
    }

    func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> EditSession<Part> {
        map(
            { $0[keyPath: path] },
            { part, current in
                var next = current
                next[keyPath: path] = part
                return next
            })
    }
}

@propertyWrapper @MainActor struct Edited<Value: Equatable>: DynamicProperty {
    private let source: Binding<Value>
    private let isPart: Bool
    private let onEditingChanged: (Bool) -> Void
    @State private var edit: Edit<Value>?
    @Environment(\.editCommit) private var commit
    @Environment(\.undoableEdit) private var undoableEdit
    @Environment(\.undoManager) private var undoManager

    private init(_ source: Binding<Value>, isPart: Bool, onEditingChanged: @escaping (Bool) -> Void) { (self.source, self.isPart, self.onEditingChanged) = (source, isPart, onEditingChanged) }

    init(_ source: Binding<Value>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) { self.init(source, isPart: false, onEditingChanged: onEditingChanged) }

    init(_ session: EditSession<Value>) { self.init(session.binding, isPart: true) { $0 ? session.begin() : session.end() } }

    var wrappedValue: Value { edit?.value ?? source.wrappedValue }

    var projectedValue: EditSession<Value> {
        EditSession(
            read: { (wrappedValue, edit?.origin) },
            begin: {
                settle(edit.take(), reverting: false)
                edit = Edit(of: source, commit: commit)
                onEditingChanged(true)
            }, write: { edit?.write($0) },
            finish: { reverting in
                let ended = edit.take()
                settle(ended, reverting: reverting)
                (ended == nil ? nil : onEditingChanged)?(false)
            })
    }

    private func settle(_ ended: Edit<Value>?, reverting: Bool) {
        switch (ended?.end(reverting: reverting), ended?.source, undoableEdit) {
        case (let previous?, let binding?, let name?) where !isPart: undoManager?.registerUndo(to: previous, in: binding, named: name)
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UndoManager {
    @MainActor func registerUndo<Value>(to previous: Value, in source: Binding<Value>, named name: LocalizedStringResource) {
        registerUndo(withTarget: self) { manager in
            let current = source.wrappedValue
            source.wrappedValue = previous
            manager.registerUndo(to: current, in: source, named: name)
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
