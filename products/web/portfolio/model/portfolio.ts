import { Array, Effect, Function, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, SchemaParser, Struct } from 'effect';
import isEmail from 'validator/lib/isEmail.js';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Prose } from '#/model/prose';

// --- [MODELS] --------------------------------------------------------------------------

const defaulted = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Type'] & S['Encoded']) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)), Schema.withConstructorDefault(Effect.succeed(value)));
const Scale = Schema.Literals(['full', 'medium', 'small']);
const Alignment = Schema.Literals(['left', 'center', 'right']);
class Composition extends Schema.Opaque<Composition>()(
    Schema.Struct({
        id: Schema.String.check(Schema.isUUID()).pipe(Schema.brand('CompositionId')),
        items: Schema.Union([Schema.Tuple([Placement]), Schema.Tuple([Placement, Placement])]),
        scale: defaulted(Scale, 'full'),
        align: defaulted(Alignment, 'center'),
    }),
) {
    static readonly Scale = Scale;
    static readonly Alignment = Alignment;
}
class Entry extends Schema.Opaque<Entry>()(
    Schema.Struct({
        id: Schema.String.check(Schema.isUUID()).pipe(Schema.brand('EntryId')),
        kind: Schema.Literals(['project', 'study']),
        title: Prose,
        year: Prose,
        location: Prose,
        description: Prose,
        role: Prose,
        credits: Prose,
        cover: Schema.optionalKey(Placement),
        compositions: defaulted(Schema.Array(Composition), []),
    }),
) {}
const uniqueIds = Schema.makeFilter(({ entries = [] }: { readonly entries?: readonly { readonly id: string; readonly compositions?: readonly { readonly id: string }[] }[] }) =>
    Array.filterMap([{ path: ['entries'], values: entries }, ...entries.map(({ compositions = [] }, index) => ({ path: ['entries', index, 'compositions'], values: compositions }))], ({ path, values }) =>
        Result.map(Result.liftPredicate(Record.keys(Record.filter(Array.groupBy(values, Struct.get('id')), Predicate.not(Predicate.isTupleOf(1)))), Array.isReadonlyArrayNonEmpty, Function.constVoid), (repeated) => ({ path, issue: `IDs repeat: ${repeated.join(', ')}` })),
    ),
);
const compact = <A, E>(schema: Schema.Codec<A, E>): Schema.Codec<A, E> => schema;
class Portfolio extends Schema.Opaque<Portfolio>()(
    Schema.Struct({
        name: Prose,
        introduction: Prose,
        email: Prose.of(Schema.String.check(Schema.makeFilter((value) => isEmail(value), { expected: 'email address' }))),
        hero: Schema.optionalKey(Placement),
        entries: defaulted(Schema.Array(Entry), []),
    }).check(uniqueIds),
) {
    static readonly Composition = Composition;
    static readonly Entry = Entry;
    static readonly Stored = class Stored extends Schema.Opaque<Stored>()(Schema.toEncoded(Portfolio).check(uniqueIds).pipe(compact)) {};
    static readonly Data = class Data extends Schema.Opaque<Data>()(
        Schema.Struct({ portfolio: Schema.Unknown, assets: Asset.Library.schema }).pipe(
            Schema.decodeTo(Schema.Struct({ portfolio: Schema.toType(Portfolio), assets: Schema.toType(Asset.Library.schema) }), {
                decode: SchemaGetter.transformEffect(({ portfolio, assets }, options) =>
                    SchemaParser.decodeUnknownEffect(Portfolio)(portfolio, options).pipe(Effect.provideService(Asset.Library, assets), Effect.mapBoth({ onFailure: (issue) => new SchemaIssue.Pointer(['portfolio'], issue), onSuccess: (resolved) => ({ portfolio: resolved, assets }) })),
                ),
                encode: SchemaGetter.transformEffect(({ portfolio, assets }, options) => Effect.map(SchemaParser.encodeEffect(Portfolio)(portfolio, options), (stored) => ({ portfolio: stored, assets }))),
            }),
            compact,
        ),
    ) {};
    static readonly assetIds = (portfolio: Portfolio) =>
        new Set(
            [...Array.fromNullishOr(portfolio.hero), ...portfolio.entries.flatMap((entry) => [...Array.fromNullishOr(entry.cover), ...entry.compositions.flatMap(Struct.get('items'))])].flatMap((placement) => [
                placement.asset.id,
                ...(placement.kind === 'video' && placement.poster !== undefined ? [placement.poster.id] : []),
            ]),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Portfolio };
