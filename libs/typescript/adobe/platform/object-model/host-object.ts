import { Predicate, Schema, SchemaAST } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const makeHostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
    const properties = SchemaAST.toType(Schema.Struct(fields).ast).propertySignatures.map(({ name, type }) => ({
        name,
        has: Predicate.hasProperty(Object.prototype, name) ? (value: object, key: PropertyKey) => Reflect.getOwnPropertyDescriptor(value, key) !== undefined : Reflect.has,
        optional: SchemaAST.isOptional(type),
        is: Schema.is(Schema.make(type)),
    }));
    return Schema.declare((value): value is Kind & Schema.Struct.Type<Fields> => Predicate.isObjectKeyword(value) && (kind === undefined || kind(value)) && properties.every(({ name, has, optional, is }) => (has(value, name) ? is(Reflect.get(value, name)) : optional)));
};
const HostObject = Object.assign(makeHostObject, {
    Callable: Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value)),
    callable: <const Fields extends Schema.Struct.Fields>(fields: Fields) => makeHostObject(fields, Predicate.isFunction),
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostObject };
