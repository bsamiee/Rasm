import { Array, Predicate, Result, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const HostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
    const struct = Schema.Struct(fields);
    const isStruct = Schema.is(struct);
    const keys = Reflect.ownKeys(fields);
    return Schema.declare(
        (value): value is Kind & typeof struct.Type =>
            Predicate.isObjectKeyword(value) && (kind === undefined || kind(value)) && isStruct(Predicate.isObject(value) ? value : Object.fromEntries(Array.filterMap(keys, (key) => (Reflect.has(value, key) ? Result.succeed([key, Reflect.get(value, key)] as const) : Result.failVoid)))),
    );
};
HostObject.Callable = Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value));

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostObject };
