import { MutableHashMap, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const remember = <Key, Value>(make: (key: Key) => Value) => {
    const held = MutableHashMap.empty<Key, Value>();
    return (key: Key) =>
        MutableHashMap.get(held, key).pipe(
            Option.getOrElse(() => {
                const value = make(key);
                MutableHashMap.set(held, key, value);
                return value;
            }),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { remember };
