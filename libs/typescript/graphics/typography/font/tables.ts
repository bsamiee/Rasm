import { Array, Effect, Match, Number, Option, Predicate, Record, Schema, SchemaGetter, Struct } from 'effect';
import { create, registerFormat } from 'fontkit/core';
import { DFont } from 'fontkit/formats/DFont';
import { TrueTypeCollection } from 'fontkit/formats/TrueTypeCollection';
import { TTFFont } from 'fontkit/formats/TTFFont';
import { Blob, Face } from 'harfbuzzjs';
import { TypographyError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const decoded = <From extends Schema.Top, To extends Schema.Top>(from: From, to: To, decode: (value: From['Type']) => To['Encoded']) => from.pipe(Schema.decodeTo(to, { decode: SchemaGetter.transform(decode), encode: SchemaGetter.forbiddenEncoding }));
const Glyphs = Schema.Array(Schema.Int);
const LazyArray = Schema.Struct({ get: Schema.declare((value): value is (index: number) => unknown => Predicate.isFunction(value)), toArray: Schema.declare((value): value is () => readonly unknown[] => Predicate.isFunction(value)) }).pipe(Schema.is, Schema.declare);
const Items = decoded(LazyArray, Schema.Array(Schema.Unknown), (lazy) => lazy.toArray());
const RangeRecord = decoded(Schema.Struct(Struct.Record(['start', 'end'], Schema.Int)), Glyphs, ({ start, end }) => (start <= end ? Array.range(start, end) : []));
const Coverage = decoded(Schema.Union([Schema.Struct({ version: Schema.Literal(1), glyphs: Glyphs }), Schema.Struct({ version: Schema.Literal(2), rangeRecords: Schema.Array(RangeRecord) })]), Glyphs, (coverage) => (coverage.version === 1 ? coverage.glyphs : coverage.rangeRecords.flat()));
class Substitution extends Schema.Opaque<Substitution>()(Schema.Struct({ coverage: Glyphs, alternates: Schema.Array(Glyphs) })) {}
const Subtable: Schema.Codec<Substitution, unknown> = Schema.Union([
    decoded(Schema.Struct({ coverage: Coverage, deltaGlyphID: Schema.Int }), Substitution, ({ coverage, deltaGlyphID }) => ({ coverage, alternates: Array.fromIterable(new Uint16Array(coverage.map(Number.sum(deltaGlyphID)))).map(Array.of) })),
    decoded(Schema.Struct({ coverage: Coverage, substitute: Items.pipe(Schema.decodeTo(Glyphs)) }), Substitution, ({ coverage, substitute }) => ({ coverage, alternates: substitute.map(Array.of) })),
    decoded(Schema.Struct({ coverage: Coverage, alternateSet: Items.pipe(Schema.decodeTo(Schema.Array(Glyphs))) }), Substitution, ({ coverage, alternateSet }) => ({ coverage, alternates: alternateSet })),
    decoded(Schema.Struct({ extension: Schema.suspend(() => Subtable) }), Substitution, Struct.get('extension')),
    decoded(Schema.Struct({ coverages: Schema.Array(Coverage) }), Substitution, ({ coverages }) => ({ coverage: coverages.flat(), alternates: [] })),
    decoded(Schema.Struct({ inputCoverage: Schema.Array(Coverage) }), Substitution, ({ inputCoverage }) => ({ coverage: inputCoverage.flat(), alternates: [] })),
    decoded(Schema.Struct({ coverage: Coverage }), Substitution, ({ coverage }) => ({ coverage, alternates: [] })),
    decoded(Schema.Struct({}), Substitution, () => ({ coverage: [], alternates: [] })),
]);
const Lookups = Schema.Array(Schema.Struct({ subTables: Schema.Array(Subtable) }));
const Fvar = Schema.Struct({ instance: Schema.Array(Schema.Struct({ nameID: Schema.Int, coord: Schema.Array(Schema.Finite), postscriptNameID: Schema.OptionFromOptionalKey(Schema.Int) })) }).pipe(Schema.withDecodingDefault(Effect.succeed({ instance: [] })));
const Instances = Schema.Struct({ fvar: Fvar });
const Container = Schema.Union([Schema.Struct({ type: Schema.Literal('TTF') }), Schema.Struct({ type: Schema.Literals(['TTC', 'DFont']), fonts: Schema.Array(Schema.Unknown) })]);
class Tables extends Schema.Opaque<Tables, { readonly brand: unique symbol }>()(
    Schema.Struct({
        numGlyphs: Schema.Int,
        availableFeatures: Schema.Array(Schema.String),
        stream: Schema.Struct({ buffer: Schema.Uint8Array }),
        directory: Schema.Struct({ tables: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['offset', 'length'], Schema.Int))) }),
        head: Schema.Struct(Struct.Record(['xMin', 'yMin', 'xMax', 'yMax'], Schema.Finite)),
        post: Schema.Struct({ isFixedPitch: Schema.Finite.pipe(Schema.decodeTo(Schema.Boolean, { decode: SchemaGetter.Boolean(), encode: SchemaGetter.Number() })), italicAngle: Schema.Finite }),
        'OS/2': Schema.OptionFromOptional(Schema.Struct({ usWeightClass: Schema.Int, usWidthClass: Schema.Int, fsType: Schema.Struct(Struct.Record(['noEmbedding', 'viewOnly', 'editable', 'noSubsetting', 'bitmapOnly'], Schema.Boolean)) })),
        'CFF ': Schema.OptionFromOptional(Schema.Struct({ topDict: Schema.Struct({ UnderlinePosition: Schema.Finite, UnderlineThickness: Schema.Finite, FontMatrix: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) }) })),
        GSUB: Schema.OptionFromOptional(Schema.Struct({ lookupList: Schema.OptionFromNullOr(LazyArray) })),
        JSTF: Schema.Struct({ scriptList: Schema.Array(Schema.Struct({ tag: Schema.String, script: Schema.Struct({ extenderGlyphs: Schema.Int.pipe(Schema.Array, Schema.OptionFromNullOr) }) })) }).pipe(Schema.withDecodingDefault(Effect.succeed({ scriptList: [] }))),
        fvar: Fvar,
    }),
) {
    static readonly members = Effect.fnUntraced(function* (data: Uint8Array, subject: string) {
        const file = yield* Effect.try({ try: () => create(data), catch: TypographyError.unreadable(subject) });
        const container = yield* Tables.#decode(Container, ['type', 'fonts'])(file, subject);
        const blob = new Blob(data);
        return Match.value(container)
            .pipe(
                Match.when({ type: 'TTF' }, () => [file]),
                Match.orElse(({ fonts }) => fonts),
            )
            .map((reader, index) => ({ reader, index, handle: new Face(blob, index) }));
    });
    static readonly instances = (reader: unknown, subject: string) => Effect.map(Tables.#decode(Instances, Struct.keys(Instances.fields))(reader, subject), ({ fvar }) => fvar.instance);
    static readonly of = (reader: unknown, subject: string) => Tables.#decode(Tables, Struct.keys(Tables.fields))(reader, subject);
    static readonly decodeLookups = (tables: Tables, indexes: readonly number[]) =>
        Option.flatMap(tables.GSUB, Struct.get('lookupList')).pipe(
            Option.match({
                onNone: () => Effect.succeed(new Map<number, readonly Substitution[]>()),
                onSome: (lookupList) =>
                    Effect.try({ try: () => indexes.map((index) => lookupList.get(index)), catch: TypographyError.unreadable('GSUB lookupList') }).pipe(
                        Effect.flatMap((raw) => Schema.decodeUnknownEffect(Lookups)(raw)),
                        Effect.map((lookups) => new Map(Array.zip(indexes, lookups.map(Struct.get('subTables'))))),
                    ),
            }),
        );
    static readonly #decode =
        <S extends Schema.Top>(schema: S, keys: readonly string[]) =>
        (target: unknown, subject: string) =>
            Effect.try({ try: () => (Predicate.isObject(target) ? Record.fromEntries(keys.map((key) => [key, Reflect.get(target, key)] as const)) : target), catch: TypographyError.unreadable(subject) }).pipe(Effect.flatMap((raw) => Schema.decodeUnknownEffect(schema)(raw, { errors: 'all' })));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[TTFFont, TrueTypeCollection, DFont].forEach(registerFormat);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tables };
