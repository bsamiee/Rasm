public import Synchronization

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Mutex {
    public borrowing func value<Key: Sendable, Entry: Sendable, Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Entry) throws(Failure) -> Entry
    where Value == BoundedCache<Key, Entry> {
        defer { extendLifetime(key) }
        switch withLock({ $0[key] }) {
        case let held?: return held
        case nil:
            let candidate = try make()
            let result = withLock { $0.resolve(forKey: key) { candidate } }
            extendLifetime((candidate, result.displaced))
            return result.value
        }
    }
}
