import { Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const BoundedCache = {
    make: <K, V>(limit: number, compute: (key: K) => V) => {
        const entries = new Map<K, V>();
        return (key: K): V =>
            Option.getOrElse(Option.fromUndefinedOr(entries.get(key)), () => {
                const oldest = entries.size >= limit ? entries.keys().next() : undefined;
                if (oldest !== undefined && oldest.done !== true) {
                    entries.delete(oldest.value);
                }
                const value = compute(key);
                entries.set(key, value);
                return value;
            });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { BoundedCache };
