internal import Concurrency

// --- [TYPES] ---------------------------------------------------------------------------

final class ProviderClients {
    private(set) var connected: [Provider: any ProviderClient] = [:]
    private let turns = AsyncLock(keyedBy: Provider.self)

    func connect(_ clients: [any ProviderClient]) { connected = Dictionary(uniqueKeysWithValues: clients.map { client in (client.provider, client) }) }

    func withTurn<Value>(_ provider: Provider, _ work: @MainActor (any ProviderClient) async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        try await turns.withLock(for: provider) { () async throws(AccountError) in
            switch connected[provider] {
            case let client?: try await work(client)
            case nil: throw .cancelled
            }
        }
    }

    func close() async {
        let closing = exchange(&connected, with: [:])
        await closing.values.concurrentForEach { [turns] client in await withTaskCancellationShield { _ = try? await turns.withLock(for: client.provider) { await client.shutdown() } } }
    }
}
