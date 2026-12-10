public import Foundation
internal import Observation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct NavigationCheckpoint<Value: Sendable>: Hashable, Sendable {
    public let name: String

    public init(_ name: String) {
        self.name = name
    }

    public init(_ type: Value.Type = Value.self, name: String? = nil) {
        self.name = name ?? String(reflecting: type)
    }
}

public enum NavigationReturnResult: Equatable, Hashable, Sendable {
    case returned
    case blockedByLock
    case checkpointNotFound
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class NavigationCheckpointRegistry {
    private struct CheckpointKey: Hashable {
        let name: String
        let valueType: ObjectIdentifier

        init<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>) {
            name = checkpoint.name
            valueType = ObjectIdentifier(Value.self)
        }
    }

    private struct Registration {
        let token: UUID
        var handler: @MainActor (any Sendable) -> Void
    }

    @ObservationIgnored private var handlers: [CheckpointKey: [Registration]] = [:]
    public private(set) var activeLocks: Set<UUID> = []

    public init() {}

    public var isLocked: Bool {
        !activeLocks.isEmpty
    }

    public func register<Value: Sendable>(
        _ checkpoint: NavigationCheckpoint<Value>,
        handler: @escaping @MainActor (Value) -> Void,
    ) -> UUID {
        let key = CheckpointKey(checkpoint)
        let token = UUID()
        let entry = Registration(token: token) { payload in
            if let typed = payload as? Value {
                handler(typed)
            }
        }
        handlers[key, default: []].append(entry)
        return token
    }

    public func updateHandler<Value: Sendable>(
        _ checkpoint: NavigationCheckpoint<Value>,
        token: UUID,
        handler: @escaping @MainActor (Value) -> Void,
    ) {
        let key = CheckpointKey(checkpoint)
        guard var entries = handlers[key],
            let index = entries.firstIndex(where: { entry in entry.token == token })
        else { return }
        entries[index].handler = { payload in
            if let typed = payload as? Value {
                handler(typed)
            }
        }
        handlers[key] = entries
    }

    public func unregister<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, token: UUID) {
        let key = CheckpointKey(checkpoint)
        handlers[key]?.removeAll { entry in entry.token == token }
        if handlers[key]?.isEmpty == true {
            handlers.removeValue(forKey: key)
        }
    }

    public func setLock(_ locked: Bool, token: UUID) {
        if locked {
            activeLocks.insert(token)
        } else {
            activeLocks.remove(token)
        }
    }

    @discardableResult
    public func returnTo<Value: Sendable>(
        _ checkpoint: NavigationCheckpoint<Value>,
        value: Value,
        ignoringLocks: Bool = false,
    ) -> NavigationReturnResult {
        guard ignoringLocks || !isLocked else { return .blockedByLock }
        let key = CheckpointKey(checkpoint)
        guard let registration = handlers[key]?.last else { return .checkpointNotFound }
        registration.handler(value)
        return .returned
    }

    @discardableResult
    public func returnTo(
        _ checkpoint: NavigationCheckpoint<Void>,
        ignoringLocks: Bool = false,
    ) -> NavigationReturnResult {
        returnTo(checkpoint, value: (), ignoringLocks: ignoringLocks)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var navigationCheckpoints: NavigationCheckpointRegistry?
}

extension View {
    public func navigationCheckpointHost(_ registry: NavigationCheckpointRegistry) -> some View {
        environment(\.navigationCheckpoints, registry)
    }

    public func navigationCheckpoint<Value: Sendable>(
        _ checkpoint: NavigationCheckpoint<Value>,
        action: @escaping @MainActor (Value) -> Void,
    ) -> some View {
        modifier(NavigationCheckpointModifier(checkpoint: checkpoint, action: action))
    }

    public func navigationCheckpoint(
        _ checkpoint: NavigationCheckpoint<Void>,
        action: @escaping @MainActor () -> Void,
    ) -> some View {
        modifier(NavigationCheckpointModifier(checkpoint: checkpoint) { _ in action() })
    }

    public func navigationLocked(_ isLocked: Bool) -> some View {
        modifier(NavigationLockModifier(isLocked: isLocked))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct NavigationCheckpointModifier<Value: Sendable>: ViewModifier {
    let checkpoint: NavigationCheckpoint<Value>
    let action: @MainActor (Value) -> Void

    @Environment(\.navigationCheckpoints) private var registry
    @State private var token: UUID?

    func body(content: Content) -> some View {
        if let registry, let token {
            registry.updateHandler(checkpoint, token: token, handler: action)
        }
        return
            content
            .onAppear {
                guard let registry else { return }
                token = registry.register(checkpoint, handler: action)
            }
            .onDisappear {
                if let registry, let token {
                    registry.unregister(checkpoint, token: token)
                }
                token = nil
            }
    }
}

private struct NavigationLockModifier: ViewModifier {
    let isLocked: Bool

    @Environment(\.navigationCheckpoints) private var registry
    @State private var lockID = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: isLocked, initial: true) { _, locked in
                registry?.setLock(locked, token: lockID)
            }
            .onDisappear {
                registry?.setLock(false, token: lockID)
            }
    }
}
