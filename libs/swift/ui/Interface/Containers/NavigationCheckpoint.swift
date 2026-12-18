internal import ConcurrencyExtras
public import Foundation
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
    private let id: ConcurrencyExtras.AnyHashableSendable?

    public init(_ id: (any Hashable & Sendable)? = nil) { self.id = id.map { ConcurrencyExtras.AnyHashableSendable($0) } }
}

@MainActor public struct NavigationContext {
    let registry: NavigationCheckpointRegistry
    let address: [UUID]
    let isActive: @MainActor () -> Bool
    let isCurrent: @MainActor () -> Bool
    let unwind: @MainActor () -> NavigationUnwind?
    let unwindChildren: @MainActor ([UUID]) -> [NavigationUnwind]

    @discardableResult public func returnTo<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, value: Value, ignoringLocks: Bool = false) -> NavigationReturnResult {
        let target = isActive() ? registry.checkpoint(checkpoint, from: address) : nil
        switch target {
        case let matched?:
            let (address, unwind, deliver) = matched
            let children = unwindChildren(address)
            let removed = unwind.removed + children.flatMap(\.removed)
            switch ignoringLocks ? nil : registry.blockingLock(removing: removed) {
            case nil:
                unwind.apply()
                children.forEach { child in child.apply() }
                deliver(value)
                return .returned
            case _?: return .blockedByLock
            }
        case nil: return .checkpointNotFound
        }
    }

    @discardableResult public func returnTo(_ checkpoint: NavigationCheckpoint<Void>, ignoringLocks: Bool = false) -> NavigationReturnResult {
        returnTo(checkpoint, value: (), ignoringLocks: ignoringLocks)
    }
}

@MainActor struct NavigationUnwind {
    let removed: [[UUID]]
    let apply: @MainActor () -> Void
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class NavigationCheckpointRegistry {
    // --- [CHECKPOINTS]

    @ObservationIgnored private var claims: OrderedDictionary<UUID, Claim> = [:]
    private struct Claim {
        let checkpoint: AnyHashable
        let address: [UUID]
        let isActive: @MainActor () -> Bool
        let unwind: @MainActor () -> NavigationUnwind?
        let deliver: @MainActor (any Sendable) -> Void
    }

    func register<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, token: UUID, context: NavigationContext, handler: @escaping @MainActor (Value) -> Void) {
        claims[token] = Claim(checkpoint: AnyHashable(checkpoint), address: context.address, isActive: context.isActive, unwind: context.unwind) { value in
            switch value {
            case let typed as Value: handler(typed)
            default: break
            }
        }
    }

    func checkpoint<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, from address: [UUID]) -> ([UUID], NavigationUnwind, @MainActor (any Sendable) -> Void)? {
        let key = AnyHashable(checkpoint)
        let best = claims.values.enumerated().lazy.filter { candidate in candidate.element.checkpoint == key && address.starts(with: candidate.element.address) && candidate.element.isActive() }.max {
            earlier, later in (earlier.element.address.count, earlier.offset) < (later.element.address.count, later.offset)
        }
        return best.flatMap { candidate in candidate.element.unwind().map { unwind in (candidate.element.address, unwind, candidate.element.deliver) } }
    }

    // --- [LOCKS]

    private var locks: [UUID: [UUID]] = [:]

    func lock(_ token: UUID, at address: [UUID]?) {
        switch (locks[token], address) {
        case (let current, let updated?) where current != updated: locks[token] = updated
        case (.some, nil): locks[token] = nil
        default: break
        }
    }

    func blockingLock(removing addresses: [[UUID]]) -> [UUID]? { locks.values.first { locked in addresses.contains { locked.starts(with: $0) } } }

    func invalidate(_ addresses: [[UUID]]) {
        let isRemoved: ([UUID]) -> Bool = { address in addresses.contains { address.starts(with: $0) } }
        claims.removeAll { isRemoved($0.value.address) }
        locks = locks.filter { !isRemoved($0.value) }
    }

    func release(_ token: UUID) {
        claims[token] = nil
        lock(token, at: nil)
    }
}

@MainActor private final class NavigationClaim {
    let token = UUID()
    weak var registry: NavigationCheckpointRegistry?
    var address: [UUID]?
    var handler: (@MainActor (any Sendable) -> Void)?

    isolated deinit { registry?.release(token) }

    func update(_ context: NavigationContext?) {
        switch address == context?.address && registry === context?.registry ? nil as NavigationContext?? : Optional(context) {
        case .some:
            registry?.release(token)
            registry = context?.registry
            address = context?.address
        case nil: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var navigationContext: NavigationContext? }

extension View {
    public func navigationCheckpoint<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, action: @escaping @MainActor (Value) -> Void) -> some View {
        modifier(
            NavigationClaimModifier(
                revision: checkpoint,
                sync: { claim in
                    claim.handler = { value in
                        switch value {
                        case let typed as Value: action(typed)
                        default: break
                        }
                    }
                },
                install: { context, claim in
                    context.registry.register(checkpoint, token: claim.token, context: context) { [weak claim] value in claim?.handler?(value) }
                }))
    }

    public func navigationLocked(_ isLocked: Bool) -> some View {
        modifier(
            NavigationClaimModifier(revision: isLocked, sync: { _ in }, install: { context, claim in context.registry.lock(claim.token, at: isLocked ? context.address : nil) }))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct NavigationClaimModifier<Revision: Equatable>: ViewModifier {
    let revision: Revision
    let sync: @MainActor (NavigationClaim) -> Void
    let install: @MainActor (NavigationContext, NavigationClaim) -> Void

    @Environment(\.navigationContext) private var context
    @State private var claim = NavigationClaim()

    func body(content: Content) -> some View {
        sync(claim)
        return content.onChange(of: context?.address, initial: true) { update() }.onChange(of: revision) { update() }
    }

    private func update() {
        claim.update(context)
        switch context {
        case let context?: install(context, claim)
        case nil: break
        }
    }
}
