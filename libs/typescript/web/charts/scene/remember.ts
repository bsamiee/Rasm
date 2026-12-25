import { MutableHashMap, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const remember = <Key, Value>(make: (key: Key) => Value) => {
    const cache = MutableHashMap.empty<Key, Value>();
    return (key: Key) =>
        MutableHashMap.get(cache, key).pipe(
            Option.getOrElse(() => {
                const value = make(key);
                MutableHashMap.set(cache, key, value);
                return value;
            }),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { remember };
