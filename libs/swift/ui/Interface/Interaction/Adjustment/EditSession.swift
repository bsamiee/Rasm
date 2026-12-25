public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum EditCommit: Hashable, CaseIterable, Sendable {
    case continuously
    case atEnd
}

@MainActor struct Edit<Value: Equatable> {
    private let source: Binding<Value>
    private let commit: EditCommit
    let origin: Value
    private var accepted: Value
    private var proposed: Value

    init(of source: Binding<Value>, commit: EditCommit) {
        let value = source.wrappedValue
        (self.source, self.commit) = (source, commit)
        (origin, accepted, proposed) = (value, value, value)
    }

    var value: Value { commit == .atEnd ? proposed : source.wrappedValue }

    private var isUndisturbed: Bool { source.wrappedValue == accepted || [source.wrappedValue, accepted].allSatisfy { value in ![value].contains(value) } }

    mutating func write(_ value: Value) {
        let isMine = isUndisturbed
        source.commit(isMine && commit == .continuously ? value : source.wrappedValue)
        (accepted, proposed) = isMine ? (source.wrappedValue, value) : (accepted, proposed)
    }

    @discardableResult func end(reverting: Bool) -> Value? {
        let isMine = isUndisturbed
        source.commit(isMine ? reverting ? origin : value : source.wrappedValue)
        return isMine && source.wrappedValue != origin ? origin : nil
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
    var binding: Binding<Value> { Binding(get: { value }, set: { set($0) }) }

    func end(reverting: Bool = false) { finish(reverting) }

    func set(_ next: Value) {
        switch (isActive, next == value) {
        case (true, _): write(next)
        case (false, true): break
        case (false, false):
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
        switch (ended?.end(reverting: reverting), undoableEdit) {
        case (let previous?, let name?) where !isPart: undoManager?.registerUndo(to: previous, in: source, named: name)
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
