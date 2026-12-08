import { Unmatched } from '@rasm/search/errors';
import { Query } from '@rasm/search/query';
import { Array, Cache, Context, Data, Duration, Effect, Equal, Exit, Function, Hash, Layer, Number, Option, Order, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { AxisFlags, type BaselineTag, type Direction, Font, StyleTag, Variation } from 'harfbuzzjs';
import { woff2Decode, woffDecode } from 'woff-lib/decode';
import { TypographyError } from '#/errors';
import { Layout } from '#/font/layout';
import { Metrics } from '#/font/metrics';
import { Names } from '#/font/names';
import { Palettes } from '#/font/palettes';
import { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINERS: Record.ReadonlyRecord<string, (data: Uint8Array) => Promise<Uint8Array>> = { wOFF: woffDecode, wOF2: woff2Decode };
const IDENTITY = ['digest', 'selection', 'instance'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Source extends Schema.Opaque<Source>()(Schema.Struct({ data: Schema.Uint8Array, postscriptName: Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeedNone)) })) {}
class Instance extends Schema.Opaque<Instance>()(
    Schema.Struct({
        coordinates: Schema.Array(Schema.Finite).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        variations: Schema.Record(Tag, Schema.Finite).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
        size: Schema.OptionFromOptionalKey(Schema.Finite.check(Schema.isGreaterThan(0))).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    }),
) {}
class Identity extends Data.Class<{ readonly digest: string; readonly selection: Source['postscriptName']; readonly instance: Instance; readonly data: Uint8Array }> {
    [Equal.symbol](that: Equal.Equal) {
        return that instanceof Identity && this.pipe(Struct.pick(IDENTITY), Equal.equals(Struct.pick(that, IDENTITY)));
    }
    [Hash.symbol]() {
        return Hash.structureKeys(this, IDENTITY);
    }
}
class Face extends Schema.Class<Face, { readonly brand: unique symbol }>('Face')({
    ...Record.map(Struct.omit(Names.ids, ['prefix']), () => Schema.OptionFromOptionalKey(Schema.String)),
    ...Struct.Record(['unitsPerEm', 'glyphCount', 'codePoints'], Schema.Int),
    outlines: Schema.OptionFromOptionalKey(Tables.Outlines),
    embedding: Schema.OptionFromOptionalKey(Tables.Embedding),
    ...Struct.Record(['weight', 'width'], Schema.Finite),
    monospace: Schema.Boolean,
    metrics: Metrics,
    layout: Layout,
    palettes: Palettes,
    languages: Tables.Languages,
    stat: Schema.Array(Tables.AxisValue.mapFields((fields) => ({ ...Struct.omit(fields, ['nameId']), name: Schema.String }))),
    axes: Schema.Array(Schema.Struct({ tag: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), ...Struct.Record(['min', 'default', 'max', 'value'], Schema.Finite), hidden: Schema.Boolean })),
    namedInstances: Schema.Array(Schema.Struct({ ...Struct.Record(['style', 'postscriptName'], Schema.OptionFromOptionalKey(Schema.String)), variations: Schema.Record(Schema.String, Schema.Finite) })),
    extenders: Schema.Record(Schema.String, Schema.Array(Schema.Int)),
    font: Schema.instanceOf(Font).pipe(Schema.encodeTo(Schema.optionalKey(Schema.Never), { decode: SchemaGetter.forbidden(() => 'Encoded face omits font data'), encode: SchemaGetter.omit() })),
}) {
    static readonly Source = Source;
    static readonly Instance = Instance;
    static readonly layer = (capacity: number) => Layer.effect(Faces, Effect.all({ digest: Digest.Digest, faces: Cache.makeWith(Face.#read, { capacity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) }) }));
    static readonly open = Effect.fn('Face.open')(function* ({ data, postscriptName }: Source, instance: Instance = Instance.make({})) {
        const { digest, faces } = yield* Faces;
        return yield* Cache.get(faces, new Identity({ digest: yield* digest.digestHex(Digest.sha256, data), selection: postscriptName, instance, data }));
    });
    static readonly #read = Effect.fnUntraced(function* ({ data, selection, instance }: Identity) {
        const subject = Option.getOrElse(selection, () => 'default face');
        const sfnt = yield* Option.match(Record.get(CONTAINERS, String.fromCodePoint(...data.subarray(0, 4))), {
            onNone: () => Effect.succeed(data),
            onSome: (decode) => Effect.tryPromise({ try: () => decode(data), catch: TypographyError.unreadable(subject) }),
        });
        const members = yield* Effect.forEach(yield* Tables.members(sfnt, subject), (handle, index) =>
            Effect.map(Tables.instances(handle), (instances) => {
                const names = Names.of(handle);
                const axisInfos = Array.sortWith(Record.values(handle.getAxisInfos()), Struct.get('axisIndex'), Order.Number);
                const postscriptName = names.find('postscriptName');
                return {
                    index,
                    handle,
                    names,
                    axisInfos,
                    base: { names: { postscriptName, fullName: names.find('fullName'), style: names.find('style') }, keys: Option.toArray(postscriptName), variations: Record.fromIterableWith(axisInfos, ({ tag, default: fallback }) => [tag, fallback]) },
                    namedInstances: instances.map((record) => ({ ...names.namedInstance(record), variations: Record.fromEntries(Array.zip(axisInfos.map(Struct.get('tag')), record.coordinates)) })),
                };
            }),
        );
        const rows = members.flatMap((member) => [member.base, ...member.namedInstances].map((row) => ({ ...row, member })));
        const named = Option.flatMap(selection, (wanted) => Array.findFirst(rows, (row) => Array.containsWith(Query.default.equivalence)(row.keys, wanted)));
        const generated = selection.pipe(
            Option.flatMap(Schema.decodeUnknownOption(Names.Generated)),
            Option.flatMap(({ prefix, variations }) =>
                Array.findFirst(members, (member) => Option.contains(member.names.prefix(), prefix) && new Set(Record.keys(variations)).isSubsetOf(new Set(Record.keys(member.base.variations)))).pipe(Option.map((member) => ({ member, variations: { ...member.base.variations, ...variations } }))),
            ),
        );
        const { member, variations } = yield* Option.match(selection, {
            onNone: () => Effect.map(Unmatched.single(members, { subject: 'face in collection', names: ({ base, index }) => [Option.getOrElse(base.names.postscriptName, () => `face ${index}`)] }), (single) => ({ member: single, variations: single.base.variations })),
            onSome: () =>
                named.pipe(
                    Option.orElse(Function.constant(generated)),
                    Effect.fromOption(() => Unmatched.of({ subject: 'face or instance', query: selection, candidates: Array.getSomes(rows.map((row) => row.names.postscriptName)) })),
                ),
        });
        const tables = yield* Tables.of(member.handle, subject);
        const requested = { ...variations, ...Record.fromEntries(Array.zip(member.axisInfos.map(Struct.get('tag')), instance.coordinates)), ...instance.variations, ...Record.getSomes({ opsz: instance.size }) };
        const axes = member.axisInfos.map(({ tag, nameId, flags, min, default: fallback, max }) => ({
            tag,
            name: member.names.findById(nameId),
            min,
            default: fallback,
            max,
            value: Record.get(requested, tag).pipe(Option.getOrElse(Function.constant(fallback)), Number.clamp({ minimum: min, maximum: max })),
            hidden: (flags & AxisFlags.HIDDEN) !== 0,
        }));
        const spelled = Record.fromIterableWith(axes, ({ tag, value }) => [tag, Names.spelled(value)]);
        const identity = yield* Option.match(
            Array.findFirst([...Option.toArray(named), member.base, ...member.namedInstances], (row) => Equal.equals(Record.map(row.variations, Names.spelled), spelled)),
            {
                onSome: (row) => Effect.succeed(row.names),
                onNone: () =>
                    member.names
                        .generated(Record.fromEntries(axes.filter(({ value, default: fallback }) => Names.spelled(value) !== Names.spelled(fallback)).map(({ tag, value }) => [tag, value] as const)))
                        .pipe(Effect.map((postscriptName) => ({ postscriptName, fullName: Option.none<string>(), style: Option.none<string>() }))),
            },
        );
        const font = new Font(member.handle);
        font.setVariations(axes.map(({ tag, value }) => new Variation(tag, value)));
        return Face.make({
            ...identity,
            family: member.names.find('family'),
            version: member.names.find('version'),
            unitsPerEm: member.handle.upem,
            glyphCount: member.handle.glyphCount(),
            codePoints: member.handle.collectUnicodes().length,
            outlines: tables.outlines,
            embedding: tables.fsType,
            ...Record.map({ weight: StyleTag.WEIGHT, width: StyleTag.WIDTH }, (tag) => font.style(tag)),
            monospace: tables.fixedPitch,
            metrics: Metrics.of({ font, tables }),
            layout: Layout.of(member.handle, member.names, tables),
            palettes: Palettes.of(member.handle, member.names),
            languages: tables.languages,
            stat: tables.axisValues.flatMap(({ values, nameId, elidable }) =>
                member.names.findById(nameId).pipe(
                    Option.map((name) => ({ values, name, elidable })),
                    Option.toArray,
                ),
            ),
            axes,
            namedInstances: member.namedInstances.map((row) => ({ style: row.names.style, postscriptName: row.names.postscriptName, variations: row.variations })),
            extenders: tables.extenders,
            font,
        });
    });

    glyph(codePoint: number) {
        return Option.fromUndefinedOr(this.font.nominalGlyph(codePoint));
    }
    draws(text: string) {
        return Iterator.from(text).every((character) => Option.isSome(this.glyph(character.codePointAt(0) ?? 0)));
    }
    advance(codePoint: number) {
        return Option.map(this.glyph(codePoint), (glyph) => this.em(this.font.glyphHAdvance(glyph)));
    }
    em(units: number) {
        return units / this.unitsPerEm;
    }
    name() {
        return Option.getOrElse(Option.firstSomeOf([this.postscriptName, this.fullName, this.family]), () => 'unnamed face');
    }
    instance(variations: Record.ReadonlyRecord<string, number>) {
        const font = new Font(this.font.face);
        font.setVariations(this.axes.map(({ tag, value }) => new Variation(tag, Option.getOrElse(Record.get(variations, tag), Function.constant(value)))));
        return font;
    }
    height(codePoint: number) {
        return Option.flatMap(this.glyph(codePoint), (glyph) => Option.map(Option.fromUndefinedOr(this.font.glyphExtents(glyph)), ({ yBearing }) => this.em(yBearing)));
    }
    colorFormats() {
        const { face } = this.font;
        return { layers: face.hasColorLayers(), paint: face.hasColorPaint(), png: face.hasColorPng(), svg: face.hasColorSvg() };
    }
    baseline(tag: BaselineTag, { script, language, direction }: { readonly script: string; readonly language: Option.Option<string>; readonly direction: Direction }) {
        return this.em(this.font.baseline(tag, direction, script, Option.getOrUndefined(language)));
    }
    sizeRatio(other: Face, metric: { readonly [K in keyof Metrics]: Metrics[K] extends Option.Option<number> ? K : never }[keyof Metrics], codePoint: number) {
        return Option.map(Option.all([this.height(codePoint), Option.filter(other.metrics[metric], Number.isGreaterThan(0))]), ([own, matched]) => own / matched);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Faces extends Context.Service<Faces, { readonly digest: Digest.Digest['Service']; readonly faces: Cache.Cache<Identity, Face, TypographyError | Unmatched | Schema.SchemaError> }>()('@rasm/typography/font/face/Faces') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Face };
