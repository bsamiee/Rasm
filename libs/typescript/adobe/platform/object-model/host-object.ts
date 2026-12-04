import { Array, Predicate, Result, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const HostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
    const members = Schema.Struct(fields);
    const isMembers = Schema.is(members);
    const keys = Array.map(members.ast.propertySignatures, Struct.get('name'));
    const matches = (value: unknown): value is Kind & typeof members.Type =>
        Predicate.isObjectKeyword(value) && (kind === undefined || kind(value)) && isMembers(Predicate.isObject(value) ? value : Object.fromEntries(Array.filterMap(keys, (key) => (Reflect.has(value, key) ? Result.succeed([key, Reflect.get(value, key)] as const) : Result.failVoid))));
    return Schema.declare(matches);
};
HostObject.Callable = Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value));

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostObject };
