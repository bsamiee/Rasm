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

    private var isUndisturbed: Bool { source.wrappedValue == accepted || source.wrappedValue != source.wrappedValue && accepted != accepted }

    mutating func write(_ value: Value) {
        let isMine = isUndisturbed
        source.commit(isMine && commit == .continuously ? value : source.wrappedValue)
        (accepted, proposed) = isMine ? (source.wrappedValue, value) : (accepted, proposed)
    }

    func end(reverting: Bool) {
        let settled = reverting ? origin : value
        source.commit(isUndisturbed ? settled : source.wrappedValue)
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
    var binding: Binding<Value> { Binding(get: { value }, set: { isActive ? write($0) : set($0) }) }

    func end(reverting: Bool = false) { finish(reverting) }

    func set(_ next: Value) {
        let steps: [() -> Void] = next == value ? [] : [begin, { write(next) }]
        steps.forEach { step in step() }
        end()
    }

    func map<Part: Equatable>(_ project: @escaping (Value) -> Part, _ embed: @escaping (Part, Value) -> Value) -> EditSession<Part> {
        EditSession<Part>(
            read: {
                let (value, origin) = read()
                return (project(value), origin.map(project))
            }, begin: begin, write: { write(embed($0, value)) }, finish: finish)
    }

    func part<Part: Equatable>(_ path: WritableKeyPath<Value, Part>) -> EditSession<Part> {
        map({ $0[keyPath: path] }) { part, current in
            var next = current
            next[keyPath: path] = part
            return next
        }
    }
}

@propertyWrapper @MainActor struct Edited<Value: Equatable>: DynamicProperty {
    private let source: Binding<Value>
    private let onEditingChanged: (Bool) -> Void
    @State private var edit: Edit<Value>?
    @Environment(\.editCommit) private var commit

    init(_ source: Binding<Value>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) { (self.source, self.onEditingChanged) = (source, onEditingChanged) }

    init(_ session: EditSession<Value>) { self.init(session.binding) { $0 ? session.begin() : session.end() } }

    var wrappedValue: Value { edit?.value ?? source.wrappedValue }

    var projectedValue: EditSession<Value> {
        EditSession(
            read: { (wrappedValue, edit?.origin) },
            begin: {
                edit.take()?.end(reverting: false)
                edit = Edit(of: source, commit: commit)
                onEditingChanged(true)
            }, write: { edit?.write($0) },
            finish: { reverting in
                let ended = edit.take()
                ended?.end(reverting: reverting)
                (ended == nil ? nil : onEditingChanged)?(false)
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var editCommit = EditCommit.continuously }

extension View { public func editCommit(_ commit: EditCommit) -> some View { environment(\.editCommit, commit) } }
