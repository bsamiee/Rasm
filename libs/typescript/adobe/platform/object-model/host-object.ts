import { Array, Effect, Option, Predicate, Result, Schema, SchemaAST, SchemaIssue, SchemaParser } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const declareHostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
    const members = SchemaAST.toType(Schema.Struct(fields).ast).propertySignatures.map(({ name, type }) => {
        const absent = SchemaAST.isOptional(type) ? Result.void : Result.fail(new SchemaIssue.MissingKey(undefined));
        const holds = Predicate.hasProperty(Object.prototype, name) ? (value: object) => Reflect.getOwnPropertyDescriptor(value, name) !== undefined : (value: object) => Reflect.has(value, name);
        return { name, absent, holds, decode: SchemaParser.decodeUnknownResult(Schema.make<Schema.Codec<unknown>>(type)) };
    });
    const isKind = (value: unknown): value is Kind => Predicate.isObjectKeyword(value) && (kind === undefined || kind(value));
    return Schema.declareConstructor<Kind & Schema.Struct.Type<Fields>>()(
        [],
        () => (value, ast, options) => {
            const issues = isKind(value) ? Array.getSomes(members.map(({ name, absent, holds, decode }) => Option.map(Result.getFailure(holds(value) ? decode(Reflect.get(value, name), options) : absent), (issue) => new SchemaIssue.Pointer([name], issue)))) : [];
            const isWhole = (held: unknown): held is Kind & Schema.Struct.Type<Fields> => isKind(held) && Array.isReadonlyArrayEmpty(issues);
            return isWhole(value) ? Effect.succeed(value) : Effect.fail(Array.match(issues, { onEmpty: () => new SchemaIssue.InvalidType(ast, value, options), onNonEmpty: (found) => new SchemaIssue.Composite(ast, found, value, options) }));
        },
        { expected: 'host object' },
    );
};
const HostObject = Object.assign(declareHostObject, { Callable: Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value), { expected: 'function' }), Collection: declareHostObject({ length: Schema.Int }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostObject };
