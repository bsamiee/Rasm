import Host

// --- [SERVICES] ------------------------------------------------------------------------

package enum AuthorizationMonitor {
    package static func changes(of permissions: [Permission]) -> AsyncStream<[Permission: Permission.Status]> {
        let (stream, continuation) = AsyncStream<[Permission: Permission.Status]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let names = Array(Set(permissions.compactMap(\.notificationName)))
        let snapshot: @Sendable () -> [Permission: Permission.Status] = {
            Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, permission.status) })
        }
        let initial = snapshot()
        continuation.yield(initial)
        guard !names.isEmpty, let wakes = try? DarwinNotification.observe(names) else {
            continuation.finish()
            return stream
        }
        let task = Task {
            var last = initial
            for await _ in wakes {
                let current = snapshot()
                if current != last {
                    last = current
                    continuation.yield(current)
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
