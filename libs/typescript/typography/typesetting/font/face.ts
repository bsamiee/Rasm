import { SearchError } from '@rasm/search/errors';
import { Query } from '@rasm/search/query';
import { Array, Cache, Context, Data, Duration, Effect, Equal, Exit, Function, Hash, Layer, Number, Option, Order, Record, Result, Schema, SchemaGetter, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { AxisFlags, type BaselineTag, Buffer, type Direction, Font, shape, StyleTag, Variation } from 'harfbuzzjs';
import { CodePointSetData } from 'icu';
import { woff2Decode, woffDecode } from 'woff-lib/decode';
import { TypographyError } from '#/errors';
import { Layout } from '#/font/layout';
import { Metrics } from '#/font/metrics';
import { Names } from '#/font/names';
import { Palettes } from '#/font/palettes';
import { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';
import { Variations } from '#/font/variations';
import { CharacterStyle } from '#/style/character';

// --- [TYPES] ---------------------------------------------------------------------------

type Presentation = 'text' | 'emoji';
type Aspect = Option.Option.Value<CharacterStyle['sizeAdjust']>['metric'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINERS: Record.ReadonlyRecord<string, (data: Uint8Array) => Promise<Uint8Array>> = { wOFF: woffDecode, wOF2: woff2Decode };
const IDENTITY = ['digest', 'selection', 'instance'] as const;
const PRESENTATIONS: ReadonlyMap<number, Presentation> = new Map([
    [0xfe_0e, 'text'],
    [0xfe_0f, 'emoji'],
]);

// --- [MODELS] --------------------------------------------------------------------------

class Source extends Schema.Opaque<Source>()(Schema.Struct({ data: Schema.Uint8Array, postscriptName: Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeedNone)) })) {}
class Synthesis extends Schema.Opaque<Synthesis>()(
    Schema.Struct({
        bold: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
        slant: Schema.OptionFromOptionalKey(CharacterStyle.fields.slope.schema.cases.Oblique.fields.angle.schema).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    }),
) {}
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
const Omitted = Schema.optionalKey(Schema.Never);
const omitFontData = <S extends Schema.Top>(schema: S) => Omitted.pipe(Schema.decodeTo(schema, { decode: SchemaGetter.forbidden(() => 'Encoded face omits font data'), encode: SchemaGetter.omit() }));
class Face extends Schema.Class<Face, { readonly brand: unique symbol }>('Face')({
    ...Record.map(Struct.omit(Names.ids, ['prefix']), () => Schema.OptionFromOptionalKey(Schema.String)),
    ...Struct.Record(['unitsPerEm', 'glyphCount'], Schema.Int),
    codePoints: Schema.ReadonlySet(Schema.Int),
    outlines: Schema.OptionFromOptionalKey(Tables.Outlines),
    embedding: Schema.OptionFromOptionalKey(Tables.Embedding),
    ...Struct.Record(['weight', 'width', 'italic'], Schema.Finite),
    monospace: Schema.Boolean,
    metrics: Metrics,
    layout: Layout,
    palettes: Palettes,
    languages: Tables.Languages,
    stat: Schema.Struct({ values: Schema.Array(Tables.AxisValue.mapFields((fields) => ({ ...Struct.omit(fields, ['nameId']), name: Schema.String }))), fallback: Schema.OptionFromOptionalKey(Schema.String) }),
    axes: Schema.Array(Schema.Struct({ tag: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), ...Struct.Record(['min', 'default', 'max', 'value'], Schema.Finite), hidden: Schema.Boolean })),
    namedInstances: Schema.Array(Schema.Struct({ ...Struct.Record(['style', 'postscriptName'], Schema.OptionFromOptionalKey(Schema.String)), variations: Schema.Record(Schema.String, Schema.Finite) })),
    sfnt: omitFontData(Schema.Struct({ data: Schema.Uint8Array, index: Schema.Int })),
    font: omitFontData(Schema.instanceOf(Font)),
}) {
    static readonly Source = Source;
    static readonly Instance = Instance;
    static readonly Synthesis = Synthesis;
    static readonly #aspects: Record.ReadonlyRecord<Aspect, (face: Face) => number> = {
        'ex-height': (face) => Option.getOrElse(Option.firstSomeOf([face.metrics.xHeight, face.height(0x78)]), () => 0.5),
        'cap-height': (face) => Option.getOrElse(Option.firstSomeOf([face.metrics.capHeight, face.height(0x48)]), () => face.metrics.extents.horizontal.ascender),
        'ch-width': (face) => Option.getOrElse(face.advance(0x30), () => 0.5),
        'ic-width': (face) => Option.getOrElse(face.advance(0x6c_34), () => 1),
        'ic-height': (face) => Option.getOrElse(face.glyph(0x6c_34).pipe(Option.map((glyph) => face.em(Math.abs(face.font.glyphVAdvance(glyph))))), () => 1),
    };
    static readonly layer = (capacity: number) => Layer.effect(Faces, Effect.all({ digest: Digest.Digest, faces: Cache.makeWith(Face.#read, { capacity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) }) }));
    static readonly open = Effect.fn('Face.open')(function* ({ data, postscriptName }: Source, instance: Instance = Instance.make({})) {
        const { digest, faces } = yield* Faces;
        return yield* Cache.get(faces, new Identity({ digest: yield* digest.digestHex(Digest.sha256, data), selection: postscriptName, instance, data }));
    });
    static readonly #read = Effect.fnUntraced(function* ({ data, selection, instance }: Identity) {
        const subject = Option.getOrElse(selection, () => 'default face');
        const sfnt = yield* Option.match(Record.get(CONTAINERS, String.fromCodePoint(...data.subarray(0, 4))), {
            onNone: () => Effect.succeed(data),
            onSome: (decode) => Effect.tryPromise({ try: () => decode(data), catch: TypographyError.from({ _tag: 'Unreadable' }, subject) }),
        });
        const members = yield* Effect.forEach(yield* Tables.members(sfnt, subject), (handle, index) =>
            Effect.gen(function* () {
                const names = Names.of(handle, yield* Tables.names(handle));
                const axisInfos = Array.sortWith(Record.values(handle.getAxisInfos()), Struct.get('axisIndex'), Order.Number);
                const postscriptName = names.find('postscriptName');
                return {
                    index,
                    handle,
                    names,
                    axisInfos,
                    base: { names: { postscriptName, fullName: names.find('fullName'), style: names.find('style') }, keys: Option.toArray(postscriptName), variations: Record.fromIterableWith(axisInfos, ({ tag, default: fallback }) => [tag, fallback]) },
                    namedInstances: yield* Effect.forEach(yield* Tables.instances(handle), (record) => Effect.map(names.namedInstance(record), (named) => ({ ...named, variations: Record.fromEntries(Array.zip(axisInfos.map(Struct.get('tag')), record.coordinates)) }))),
                };
            }),
        );
        const rows = members.flatMap((member) => [member.base, ...member.namedInstances].map((row) => ({ ...row, member })));
        const named = Option.flatMap(selection, (wanted) => Array.findFirst(rows, (row) => Array.containsWith(Query.default.equivalence)(row.keys, wanted)));
        const generated = selection.pipe(
            Option.flatMap(decodeGenerated),
            Option.flatMap(({ prefix, variations }) =>
                Array.findFirst(members, (member) => Option.contains(member.names.prefix(), prefix) && new Set(Record.keys(variations)).isSubsetOf(new Set(Record.keys(member.base.variations)))).pipe(Option.map((member) => ({ member, variations: { ...member.base.variations, ...variations } }))),
            ),
        );
        const { member, variations } = yield* Option.match(selection, {
            onNone: () => Effect.map(SearchError.single(members, { subject: 'face in collection', names: ({ base, index }) => [Option.getOrElse(base.names.postscriptName, () => `face ${index}`)] }), (single) => ({ member: single, variations: single.base.variations })),
            onSome: () =>
                named.pipe(
                    Option.orElse(Function.constant(generated)),
                    Effect.fromOption(() => SearchError.of({ subject: 'face or instance', query: selection, candidates: Array.filterMap(rows, (row) => Result.fromOption(row.names.postscriptName, Function.constVoid)) })),
                ),
        });
        const tables = yield* Tables.of(member.handle, subject);
        const requested = { ...variations, ...Record.getSomes({ [Variations.registered.size]: instance.size }), ...Record.fromEntries(Array.zip(member.axisInfos.map(Struct.get('tag')), instance.coordinates)), ...instance.variations };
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
            codePoints: new Set(member.handle.collectUnicodes()),
            outlines: tables.outlines,
            embedding: tables.fsType,
            ...Record.map({ weight: StyleTag.WEIGHT, width: StyleTag.WIDTH }, (tag, style) => Option.getOrElse(Option.liftPredicate(font.style(tag), Schema.is(CharacterStyle.fields[style])), () => CharacterStyle.make({})[style])),
            italic: font.style(StyleTag.ITALIC),
            monospace: tables.fixedPitch,
            metrics: Metrics.of({ font, tables }),
            layout: Layout.of(member.handle, member.names, tables),
            palettes: Palettes.of(member.handle, member.names),
            languages: tables.languages,
            stat: {
                values: tables.stat.values.flatMap(({ nameId, ...value }) => Option.match(member.names.findById(nameId), { onNone: Array.empty, onSome: (name) => [{ ...value, name }] })),
                fallback: Option.flatMap(tables.stat.fallbackNameId, (id) => member.names.findById(id)),
            },
            axes,
            namedInstances: member.namedInstances.map((row) => ({ style: row.names.style, postscriptName: row.names.postscriptName, variations: row.variations })),
            sfnt: { data: sfnt, index: member.index },
            font,
        });
    });

    glyph(codePoint: number) {
        return Option.fromUndefinedOr(this.font.nominalGlyph(codePoint));
    }
    covers(cluster: string, presentation?: Presentation) {
        return Array.match(
            Iterator.from(cluster)
                .map((character) => character.codePointAt(0) ?? 0)
                .toArray(),
            {
                onEmpty: Function.constTrue,
                onNonEmpty: ([base, ...marks]) => {
                    const selector = Option.filter(Array.head(marks), (point) => CodePointSetData.variationSelectorForChar(point));
                    const composed = cluster.normalize('NFC');
                    const single = composed.codePointAt(0) ?? 0;
                    return (
                        (((CodePointSetData.defaultIgnorableCodePointForChar(base) || this.font.glyph(base, Option.getOrUndefined(selector)) !== undefined || (Option.exists(selector, (point) => PRESENTATIONS.has(point) || Option.isSome(this.glyph(point))) && Option.isSome(this.glyph(base)))) &&
                            marks.every((point) => CodePointSetData.defaultIgnorableCodePointForChar(point) || Option.isSome(this.glyph(point)))) ||
                            (String.fromCodePoint(single) === composed && Option.isSome(this.glyph(single)))) &&
                        !selector.pipe(
                            Option.flatMapNullishOr((point) => PRESENTATIONS.get(point)),
                            Option.orElse(() => Option.fromUndefinedOr(presentation)),
                            Option.exists((wanted) => {
                                const buffer = new Buffer();
                                buffer.addText(cluster);
                                buffer.guessSegmentProperties();
                                shape(this.font, buffer);
                                const { face } = this.font;
                                return wanted !== (buffer.getGlyphInfos().some(({ codepoint }) => face.glyphHasColorPaint(codepoint) || Array.isArrayNonEmpty(face.getGlyphColorLayers(codepoint)) || this.font.getGlyphColorPng(codepoint) !== undefined || face.glyphSvg(codepoint) !== undefined) ? 'emoji' : 'text');
                            }),
                        )
                    );
                },
            },
        );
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
    instance(variations: Record.ReadonlyRecord<string, number>, synthesis: Synthesis = Synthesis.make({})) {
        const font = new Font(this.font.face);
        const strength = synthesis.bold ? 1 / 24 : 0;
        font.setVariations(this.axes.map(({ tag, value }) => new Variation(tag, Option.getOrElse(Record.get(variations, tag), Function.constant(value)))));
        font.setSyntheticBold(strength, strength, true);
        font.setSyntheticSlant(Math.tan((Option.getOrElse(synthesis.slant, () => 0) * Math.PI) / 180));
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
    aspect(metric: Aspect) {
        return Face.#aspects[metric](this);
    }
    [Equal.symbol](that: Equal.Equal): boolean {
        return this === that;
    }
    [Hash.symbol](): number {
        return Hash.random(this);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Faces extends Context.Service<Faces, { readonly digest: Digest.Digest['Service']; readonly faces: Cache.Cache<Identity, Face, TypographyError | SearchError | Schema.SchemaError> }>()('@rasm/typography/font/face/Faces') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGenerated = Schema.decodeUnknownOption(Names.Generated);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Face };
