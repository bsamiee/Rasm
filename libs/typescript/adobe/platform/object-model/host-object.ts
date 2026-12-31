import { Option, Predicate, Result, Schema, SchemaAST, SchemaIssue, SchemaParser } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const declareHostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, isKind?: Predicate.Refinement<object, Kind>) => {
    const members = SchemaAST.toType(Schema.Struct(fields).ast).propertySignatures.map(({ name, type }) => {
        const absence = SchemaAST.isOptional(type) ? Result.void : Result.fail(new SchemaIssue.MissingKey(undefined));
        const isPresent = Predicate.hasProperty(Object.prototype, name) ? (value: object) => Reflect.getOwnPropertyDescriptor(value, name) !== undefined : (value: object) => Reflect.has(value, name);
        return { name, absence, isPresent, decode: SchemaParser.decodeUnknownResult(Schema.make<Schema.Codec<unknown>>(type)) };
    });
    return Schema.declare((value): value is Kind & Schema.Struct.Type<Fields> => Predicate.isObjectKeyword(value) && (isKind === undefined || isKind(value)), { expected: 'host object' }).check(
        Schema.makeFilter((value: object, _, options) => members.flatMap(({ name, absence, isPresent, decode }) => Option.toArray(Result.getFailure(isPresent(value) ? decode(Reflect.get(value, name), options) : absence)).map((issue) => ({ path: [name], issue })))),
    );
};

const HostObject = Object.assign(declareHostObject, { Callable: Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value), { expected: 'function' }), Collection: declareHostObject({ length: Schema.Int }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostObject };
