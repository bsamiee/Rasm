import { Array, Predicate, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Callable = Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value));
const HostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
    const members = Schema.Struct(fields);
    return Schema.declare(
        (value: unknown): value is Kind & typeof members.Type =>
            Predicate.isObjectKeyword(value) &&
            (kind === undefined || kind(value)) &&
            Schema.is(members)(
                Record.fromIterableWith(
                    Array.filter(Struct.keys(fields), (key) => Reflect.has(value, key)),
                    (key) => [key, Reflect.get(value, key)],
                ),
            ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Callable, HostObject };
