import { encode } from '@rasm/object-model/encode.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { UxpHost } from '@rasm/uxp/host';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, Effect, Function, flow, identity, Match, Option, Predicate, Record, Result, Schema, SchemaAST } from 'effect';
import { InDesign } from '#/application';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields<Host, Computed extends string = never> = Partial<Record.ReadonlyRecord<Extract<keyof Host, string> | Computed, unknown>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPlain = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
const isObjectModelError = Schema.is(ObjectModelError);
const reference = (object: InDesignDOMObject<unknown>) => {
    const valid = object.isValid;
    const name: unknown = valid && InDesign.is.Named(object) ? object.name : undefined;
    return Specifier.Reference.make({ type: object.constructorName, specifier: object.toSpecifier(), name: Option.liftPredicate(name, Predicate.isString), valid });
};
const collection = (items: Predicate.Refinement.Out<typeof InDesign.is.Collection>) => ({ type: items.constructorName, length: items.length, specifier: Option.map(Option.fromNullishOr(items.everyItem()), (every) => every.toSpecifier()) });
const encoding: Parameters<typeof encode>[1] = {
    describe: Match.type<object>().pipe(
        Match.when(InDesign.is.Enumerator, String),
        Match.when(
            InDesign.is.Collection,
            flow(collection, ({ specifier, ...held }) => ({ ...held, ...Record.getSomes({ specifier }) })),
        ),
        Match.when(InDesign.is.Object, flow(reference, Specifier.encodeReference, Option.getOrUndefined)),
        Match.orElse(Function.constUndefined),
    ),
    replace: Match.type<object>().pipe(
        Match.when(Option.isOption, Option.getOrUndefined),
        Match.when(Result.isResult, Result.match({ onSuccess: (success) => ({ _tag: 'Success', success }), onFailure: (failure) => ({ _tag: 'Failure', failure }) })),
        Match.when(Predicate.isPromise, () => {
            throw ObjectModelError.invalid('Promise value: reads are synchronous')();
        }),
        Match.when(Schema.is(UxpHost.Entry), ({ url }) => String(url)),
        Match.when(Predicate.isError, flow(Schema.encodeOption(Schema.Defect()), Option.getOrUndefined)),
        Match.when(
            Predicate.isMap,
            Record.fromIterableWith(([name, value]) => [String(name), value] as const),
        ),
        Match.when(Predicate.isSet, Array.fromIterable),
        Match.orElse(identity),
    ),
};
const encoded = (value: unknown): unknown => encode(value, encoding);
const pickValue: (ast: SchemaAST.AST, value: unknown, skipped?: readonly PropertyKey[]) => unknown = Match.fn((...[ast, value]: Parameters<typeof pickValue>) => ({ ast, value })).pipe(
    Match.when({ ast: SchemaAST.isSuspend }, ({ ast, value }) => pickValue(ast.thunk(), value)),
    Match.when({ ast: SchemaAST.isUnion }, ({ ast, value }) =>
        pickValue(
            ast.types.find((member) =>
                SchemaAST.isObjects(member)
                    ? Predicate.isObject(value) && member.propertySignatures.every(({ name, type }) => name !== '_tag' || !SchemaAST.isLiteral(type) || (InDesign.is.Object(value) && value.constructorName === type.literal))
                    : SchemaAST.isArrays(member) && (Array.isArray(value) || InDesign.is.Collection(value)),
            ) ?? SchemaAST.unknown,
            value,
        ),
    ),
    Match.when({ ast: SchemaAST.isArrays, value: InDesign.is.Collection }, ({ ast, value }) => pickValue(ast, value.everyItem().getElements())),
    Match.when({ ast: SchemaAST.isArrays, value: (items: unknown): items is readonly unknown[] => Array.isArray(items) }, ({ ast, value }) => Array.map(value, (item, index) => pickValue(ast.elements[index] ?? ast.rest[0] ?? SchemaAST.unknown, item))),
    Match.when({ value: InDesign.is.Collection }, ({ value }) => value),
    Match.when({ ast: SchemaAST.isObjects, value: Predicate.isObjectOrArray }, ({ ast, value }, _ast, _value, skipped = []) =>
        Array.match(ast.propertySignatures, {
            onEmpty: () => value,
            onNonEmpty: (signatures) => {
                const held: Record.ReadonlyRecord<string, unknown> = InDesign.is.Object(value) && signatures.some(({ name }) => name === ('specifier' satisfies keyof typeof Specifier.Reference.fields)) ? reference(value) : {};
                const fields = Array.filterMap(signatures, ({ name, type }) =>
                    Predicate.isString(name) && !skipped.includes(name) && !Record.has(held, name)
                        ? Result.try((): unknown => (name === '_tag' && SchemaAST.isLiteral(type) ? type.literal : Reflect.get(value, name))).pipe(
                              Result.filterOrFail((property) => Predicate.isNotNullish(property) && !InDesign.isNothing(property), Function.constVoid),
                              Result.map((property) => [name, pickValue(type, property)] as const),
                          )
                        : Result.failVoid,
                );
                return { ...held, ...Record.fromEntries(fields) };
            },
        }),
    ),
    Match.orElse(({ value }) => value),
);

const Fields = {
    isPlain,
    reference,
    collection,
    encoded,
    pick: (schema: Schema.Top, value: object, skipped: readonly PropertyKey[] = []): Record.ReadonlyRecord<string, unknown> => Option.getOrElse(Option.liftPredicate(pickValue(SchemaAST.toEncoded(schema.ast), value, skipped), isPlain), Record.empty),
    read: <S extends Schema.Top>(schema: S, subject: string, value: () => unknown) =>
        Effect.try({ try: () => encoded(value()), catch: (cause) => (isObjectModelError(cause) ? cause : ObjectModelError.refused(subject)(cause)) }).pipe(Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.toCodecJson(schema)), Effect.orDie))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fields };
