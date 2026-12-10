public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum NavigationReturnResult: Equatable, Hashable, Sendable {
    case returned
    case blockedByLock
    case checkpointNotFound
}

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
        let handler: @MainActor (any Sendable) -> Void

        init<Value: Sendable>(token: UUID = UUID(), handler: @escaping @MainActor (Value) -> Void) {
            self.token = token
            self.handler = { payload in
                if let typed = payload as? Value { handler(typed) }
            }
        }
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
        let entry = Registration(handler: handler)
        handlers[CheckpointKey(checkpoint), default: []].append(entry)
        return entry.token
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
        entries[index] = Registration(token: token, handler: handler)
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
    private struct Registration {
        let registry: NavigationCheckpointRegistry
        let checkpoint: NavigationCheckpoint<Value>
        let token: UUID
    }

    let checkpoint: NavigationCheckpoint<Value>
    let action: @MainActor (Value) -> Void
    private let actionRevision = UUID()

    @Environment(\.navigationCheckpoints) private var registry
    @State private var isVisible = false
    @State private var registration: Registration?

    func body(content: Content) -> some View {
        content
            .onAppear {
                isVisible = true
                synchronizeRegistration()
            }
            .onChange(of: actionRevision) {
                synchronizeRegistration()
            }
            .onChange(of: registry.map(ObjectIdentifier.init)) {
                synchronizeRegistration()
            }
            .onDisappear {
                isVisible = false
                synchronizeRegistration()
            }
    }

    private func synchronizeRegistration() {
        let activeRegistry = isVisible ? registry : nil
        if let registration, registration.registry === activeRegistry, registration.checkpoint == checkpoint {
            registration.registry.updateHandler(checkpoint, token: registration.token, handler: action)
            return
        }
        if let registration {
            registration.registry.unregister(registration.checkpoint, token: registration.token)
        }
        registration = activeRegistry.map { registry in
            Registration(registry: registry, checkpoint: checkpoint, token: registry.register(checkpoint, handler: action))
        }
    }
}

private struct NavigationLockModifier: ViewModifier {
    let isLocked: Bool

    @Environment(\.navigationCheckpoints) private var registry
    @State private var lockID = UUID()
    @State private var isVisible = false
    @State private var appliedRegistry: NavigationCheckpointRegistry?

    func body(content: Content) -> some View {
        content
            .onAppear {
                isVisible = true
                synchronizeLock()
            }
            .onChange(of: isLocked ? registry.map(ObjectIdentifier.init) : nil) {
                synchronizeLock()
            }
            .onDisappear {
                isVisible = false
                synchronizeLock()
            }
    }

    private func synchronizeLock() {
        let target = isVisible && isLocked ? registry : nil
        guard appliedRegistry !== target else { return }
        appliedRegistry?.setLock(false, token: lockID)
        target?.setLock(true, token: lockID)
        appliedRegistry = target
    }
}
