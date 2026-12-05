import { Predicate, Schema, SchemaAST } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const HostObject = Object.assign(
    <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
        const properties = SchemaAST.toType(Schema.Struct(fields).ast).propertySignatures.map(({ name, type }) => ({ name, has: Object.hasOwn(Object.prototype, name) || name === '__proto__' ? Object.hasOwn : Reflect.has, optional: SchemaAST.isOptional(type), is: Schema.is(Schema.make(type)) }));
        return Schema.declare((value): value is Kind & Schema.Struct.Type<Fields> => Predicate.isObjectKeyword(value) && (kind === undefined || kind(value)) && properties.every(({ name, has, optional, is }) => (has(value, name) ? is(Reflect.get(value, name)) : optional)));
    },
    { Callable: Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value)) } as const,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostObject };
