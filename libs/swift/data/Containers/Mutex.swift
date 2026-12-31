public import Synchronization

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Mutex {
    public borrowing func value<Key: Sendable, Entry: Sendable, Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Entry) throws(Failure) -> Entry
    where Value == BoundedCache<Key, Entry> {
        defer { extendLifetime(key) }
        switch withLock({ $0[key] }) {
        case let held?: return held
        case nil:
            let made = try make()
            let result = withLock { cache in cache.resolve(forKey: key) { made } }
            extendLifetime(made)
            extendLifetime(result.displaced)
            return result.value
        }
    }
}
