// --- [OPERATIONS] ----------------------------------------------------------------------

const BoundedCache = {
    make: <K, V>(limit: number, compute: (key: K) => V) => {
        const entries = new Map<K, V>();
        return (key: K): V =>
            entries.getOrInsertComputed(key, (missing) => {
                entries
                    .keys()
                    .take(Math.max(0, entries.size + 1 - limit))
                    .forEach((evicted) => {
                        entries.delete(evicted);
                    });
                return compute(missing);
            });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { BoundedCache };
