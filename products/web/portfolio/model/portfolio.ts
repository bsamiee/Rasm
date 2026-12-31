import { Array, Effect, Option, Predicate, Schema, SchemaGetter, SchemaIssue, SchemaParser, String, Struct } from 'effect';
import isEmail from 'validator/lib/isEmail.js';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { optionalText } from '#/model/optional-text';
import { Placement } from '#/model/placement';

// --- [TYPES] ---------------------------------------------------------------------------

const withDefault = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Type'] & S['Encoded']) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)), Schema.withConstructorDefault(Effect.succeed(value)));
const Scale = Schema.Literals(['full', 'medium', 'small']);
const Alignment = Schema.Literals(['left', 'center', 'right']);
const composition = Schema.Struct({ id: Schema.String.check(Schema.isUUID()).pipe(Schema.brand('CompositionId')), items: Schema.Union([Schema.Tuple([Placement]), Schema.Tuple([Placement, Placement])]), scale: withDefault(Scale, 'full'), align: withDefault(Alignment, 'center') });

const entry = Schema.Struct({
    id: Schema.String.check(Schema.isUUID()).pipe(Schema.brand('EntryId')),
    kind: Schema.Literals(['project', 'study']),
    ...Struct.Record(['title', 'year', 'location', 'description', 'role', 'credits'], optionalText()),
    cover: Schema.optionalKey(Placement),
    compositions: withDefault(Schema.Array(composition), []),
});

const uniqueIds = Schema.makeFilter(({ entries = [] }: { readonly entries?: readonly { readonly id: string; readonly compositions?: readonly { readonly id: string }[] }[] }) =>
    [{ path: ['entries'], items: entries }, ...entries.map(({ compositions = [] }, index) => ({ path: ['entries', index, 'compositions'], items: compositions }))].flatMap(({ path, items }) => {
        const ids = items.map(({ id }) => id);
        const first = new Map(ids.map((id, index) => [id, index] as const).toReversed());
        const repeated = new Set(ids.filter((id, index) => first.get(id) !== index));
        return repeated.size === 0 ? [] : [{ path, issue: `IDs repeat: ${[...repeated].join(', ')}` }];
    }),
);

class Portfolio extends Schema.Opaque<Portfolio>()(
    Schema.Struct({ ...Struct.Record(['name', 'introduction'], optionalText()), email: optionalText(Schema.String.check(Schema.makeFilter((value) => isEmail.default(value), { expected: 'email address' }))), hero: Schema.optionalKey(Placement), entries: withDefault(Schema.Array(entry), []) }).check(uniqueIds),
) {
    static readonly Composition = Object.assign(composition, {
        Scale,
        Alignment,
        caption: ({ items }: typeof composition.Type) => Option.liftPredicate(Labels.format.list(items.map(({ caption }) => caption).filter(Predicate.isNotUndefined)), String.isNonEmpty),
        label: ({ items }: typeof composition.Type) => Labels.format.list(items.map(Placement.title)),
    });

    static readonly Entry = Object.assign(entry, { label: ({ title }: typeof entry.Type) => title ?? 'Untitled entry' });
    static readonly Stored = Schema.revealCodec(Schema.toEncoded(Portfolio).check(uniqueIds));

    static readonly Document = Schema.revealCodec(
        Schema.Struct({ portfolio: Schema.Unknown, assets: Asset.Library.schema }).pipe(
            Schema.decodeTo(Schema.Struct({ portfolio: Schema.toType(Portfolio), assets: Schema.toType(Asset.Library.schema) }), {
                decode: SchemaGetter.transformEffect(({ portfolio, assets }, options) =>
                    decodePortfolio(portfolio, options).pipe(Effect.provideService(Asset.Library, assets), Effect.mapBoth({ onFailure: (issue) => new SchemaIssue.Pointer(['portfolio'], issue), onSuccess: (decoded) => ({ portfolio: decoded, assets }) })),
                ),
                encode: SchemaGetter.transformEffect(({ portfolio, assets }, options) => Effect.map(encodePortfolio(portfolio, options), (encoded) => ({ portfolio: encoded, assets }))),
            }),
        ),
    );

    static readonly assetIds = ({ hero, entries }: Portfolio) =>
        new Set(
            [...Array.fromNullishOr(hero), ...entries.flatMap(({ cover, compositions }) => [...Array.fromNullishOr(cover), ...compositions.flatMap(Struct.get('items'))])].flatMap((placement) => [placement.asset.id, ...(placement.kind === 'video' ? Array.fromNullishOr(placement.poster) : []).map(Struct.get('id'))]),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePortfolio = SchemaParser.decodeUnknownEffect(Portfolio);
const encodePortfolio = SchemaParser.encodeEffect(Portfolio);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Portfolio };
