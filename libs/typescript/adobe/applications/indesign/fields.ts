import { encode } from '@rasm/object-model/encode.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { isRecord } from '@rasm/object-model/is-record.es5';
import { Specifier } from '@rasm/object-model/specifier';
import { UxpHost } from '@rasm/uxp/host';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, Effect, Function, flow, identity, Match, Option, Predicate, Record, Result, Schema, SchemaAST } from 'effect';
import { InDesign } from '#/application';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields<Host, Computed extends string = never> = Partial<Record.ReadonlyRecord<Extract<keyof Host, string> | Computed, unknown>>;
type Compute<E, R> = (object: InDesignDOMObject<unknown>) => Record.ReadonlyRecord<string, Effect.Effect<unknown, E, R>>;

interface Node {
    readonly ast: SchemaAST.AST;
    readonly value: unknown;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reference = (object: InDesignDOMObject<unknown>) => {
    const valid = object.isValid;
    const name: unknown = valid && InDesign.is.Named(object) ? object.name : undefined;
    return Specifier.Reference.make({ type: object.constructorName, specifier: object.toSpecifier(), name: Option.liftPredicate(name, Predicate.isString), valid });
};

const collectionReference = (items: Predicate.Refinement.Out<typeof InDesign.is.Collection>) => ({ type: items.constructorName, length: items.length, specifier: Option.map(Option.fromNullishOr(items.everyItem()), (every) => every.toSpecifier()) });

const Fields = {
    reference,
    collectionReference,
    isRecord: (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && isRecord(value),
    encode: (value: unknown) => encode(value, encoding),
    read: <S extends Schema.Top, E = never, R = never>(schema: S, subject: string, value: () => unknown, compute: Compute<E, R> = Record.empty) => {
        const refusal = (cause: unknown) => (isObjectModelError(cause) ? cause : ObjectModelError.refused(subject)(cause));
        return Effect.try({ try: value, catch: refusal }).pipe(
            Effect.flatMap((native) => pickBy(compute)({ ast: SchemaAST.toEncoded(schema.ast), value: native })),
            Effect.flatMap((fields) => Effect.try({ try: () => Fields.encode(fields), catch: refusal })),
            Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.toCodecJson(schema)), Effect.orDie)),
        );
    },
} as const;

const encoding: Parameters<typeof encode>[1] = {
    describe: Match.type<object>().pipe(
        Match.when(InDesign.is.Enumerator, String),
        Match.when(
            InDesign.is.Collection,
            flow(collectionReference, ({ specifier, ...collection }) => ({ ...collection, ...Record.getSomes({ specifier }) })),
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

const isObjectModelError = Schema.is(ObjectModelError);

const pickBy = <E, R>(compute: Compute<E, R>) => {
    const pick: (node: Node) => Effect.Effect<unknown, E, R> = Match.type<Node>().pipe(
        Match.withReturnType<Effect.Effect<unknown, E, R>>(),
        Match.when({ value: Option.isOption }, ({ ast, value }) => pick({ ast, value: Option.getOrUndefined(value) })),
        Match.when({ ast: SchemaAST.isSuspend }, ({ ast, value }) => pick({ ast: ast.thunk(), value })),
        Match.when({ ast: SchemaAST.isUnion }, ({ ast, value }) =>
            pick({
                ast:
                    ast.types.find((member) =>
                        SchemaAST.isObjects(member) ? Predicate.isObject(value) && member.propertySignatures.every(({ name, type }) => name !== '_tag' || !SchemaAST.isLiteral(type) || tagOf(value) === type.literal) : SchemaAST.isArrays(member) && (Array.isArray(value) || InDesign.is.Collection(value)),
                    ) ?? SchemaAST.unknown,
                value,
            }),
        ),
        Match.when({ ast: SchemaAST.isArrays, value: InDesign.is.Collection }, ({ ast, value }) => pick({ ast, value: value.everyItem().getElements() })),
        Match.when({ ast: SchemaAST.isArrays, value: (items: unknown): items is readonly unknown[] => Array.isArray(items) }, ({ ast, value }) => Effect.forEach(value, (item, index) => pick({ ast: ast.elements[index] ?? ast.rest[0] ?? SchemaAST.unknown, value: item }))),
        Match.when({ value: InDesign.is.Collection }, ({ value }) => Effect.succeed(value)),
        Match.when({ ast: isStruct, value: isReadable }, ({ ast, value }) => {
            const referenceFields: Record.ReadonlyRecord<string, unknown> = InDesign.is.Object(value) && ast.propertySignatures.some(({ name }) => name === ('specifier' satisfies keyof typeof Specifier.Reference.fields)) ? reference(value) : {};
            const computedFields = InDesign.is.Object(value) ? compute(value) : {};
            const fields = Effect.forEach(
                ast.propertySignatures.filter((signature): signature is typeof signature & { readonly name: string } => Predicate.isString(signature.name) && !Record.has(referenceFields, signature.name)),
                ({ name, type }) =>
                    (computedFields[name] ?? Effect.sync(() => (name === '_tag' && SchemaAST.isLiteral(type) ? type.literal : Option.getOrUndefined(Option.liftThrowable((): unknown => Reflect.get(value, name))())))).pipe(
                        Effect.flatMap((property) => (InDesign.isNothing(property) ? Effect.undefined : pick({ ast: type, value: property ?? undefined }))),
                        Effect.map((property) => (property === undefined ? [] : [[name, property] as const])),
                    ),
            );
            return Effect.map(fields, (read) => ({ ...referenceFields, ...Record.fromEntries(read.flat()) }));
        }),
        Match.orElse(({ value }) => Effect.succeed(value)),
    );
    return pick;
};

const isReadable = (value: unknown): value is object => Predicate.isObjectOrArray(value) && (InDesign.is.Object(value) || !Predicate.hasProperty(value, 'toJSON'));
const isStruct = (ast: SchemaAST.AST): ast is SchemaAST.Objects => SchemaAST.isObjects(ast) && Array.isReadonlyArrayNonEmpty(ast.propertySignatures);
const tagOf = (value: object): unknown => (InDesign.is.Object(value) ? value.constructorName : Reflect.get(value, '_tag'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fields };
