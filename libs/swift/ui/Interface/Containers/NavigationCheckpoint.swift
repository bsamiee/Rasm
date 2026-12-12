internal import ConcurrencyExtras
internal import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum NavigationReturnResult: Sendable {
    case returned
    case blockedByLock
    case checkpointNotFound
}

// --- [MODELS] --------------------------------------------------------------------------

public struct NavigationCheckpoint<Value: Sendable>: Hashable, Sendable {
    private let id: AnyHashableSendable?

    public init(_ id: (any Hashable & Sendable)? = nil) { self.id = id.map { base in AnyHashableSendable(base) } }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class NavigationCheckpointRegistry: Equatable {
    @ObservationIgnored private var registrations: OrderedDictionary<UUID, (checkpoint: AnyHashable, handler: @MainActor (any Sendable) -> NavigationReturnResult?)> = [:]
    private var locks: Set<UUID> = []

    public init() {}

    public nonisolated static func == (lhs: NavigationCheckpointRegistry, rhs: NavigationCheckpointRegistry) -> Bool { lhs === rhs }

    public var isLocked: Bool { !locks.isEmpty }

    @discardableResult public func returnTo<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, value: Value, ignoringLocks: Bool = false) -> NavigationReturnResult {
        isLocked && !ignoringLocks ? .blockedByLock : registrations.values.last { entry in entry.checkpoint == AnyHashable(checkpoint) }?.handler(value) ?? .checkpointNotFound
    }

    @discardableResult public func returnTo(_ checkpoint: NavigationCheckpoint<Void>, ignoringLocks: Bool = false) -> NavigationReturnResult {
        returnTo(checkpoint, value: (), ignoringLocks: ignoringLocks)
    }

    func register<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, token: UUID, handler: @escaping @MainActor (Value) -> Void) {
        registrations[token] = (checkpoint, { value in (value as? Value).map(handler).map { .returned } })
    }

    func lock(_ token: UUID) { locks.insert(token) }

    func release(_ token: UUID) {
        registrations[token] = nil
        locks.remove(token)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func navigationCheckpoint<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, action: @escaping @MainActor (Value) -> Void) -> some View {
        modifier(NavigationClaimModifier(revision: UUID()) { registry, token in registry.register(checkpoint, token: token, handler: action) })
    }

    public func navigationLocked(_ isLocked: Bool) -> some View { modifier(NavigationClaimModifier(isHeld: isLocked) { registry, token in registry.lock(token) }) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct NavigationClaimModifier: ViewModifier {
    var isHeld = true
    var revision: UUID?
    let claim: @MainActor (NavigationCheckpointRegistry, UUID) -> Void

    @Environment(NavigationCheckpointRegistry.self) private var registry: NavigationCheckpointRegistry?
    @State private var token = UUID()
    @State private var isVisible = false

    func body(content: Content) -> some View {
        let holder = isVisible && isHeld ? registry : nil
        content.onAppear { isVisible = true }.onChange(of: holder) { previous, current in
            previous?.release(token)
            current.map { registry in claim(registry, token) }
        }.onChange(of: revision) { holder.map { registry in claim(registry, token) } }.onDisappear {
            isVisible = false
            holder?.release(token)
        }
    }
}
