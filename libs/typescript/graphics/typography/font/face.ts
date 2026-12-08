import { Unmatched } from '@rasm/search/errors';
import { Query } from '@rasm/search/query';
import { Array, Deferred, Effect, Equal, Exit, Function, flow, Match, MutableHashMap, Number, Option, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { create } from 'fontkit';
import { AxisFlags, Blob, Font, Variation } from 'harfbuzzjs';
import { woff2Decode, woffDecode } from 'woff-lib/decode';
import { TypographyError } from '#/errors';
import { Color } from '#/font/color';
import { Layout } from '#/font/layout';
import { Member } from '#/font/member';
import { Metrics } from '#/font/metrics';
import { Names } from '#/font/names';
import { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';

// --- [TYPES] ---------------------------------------------------------------------------

interface Identity {
    readonly digest: string;
    readonly selection: Source['postscriptName'];
    readonly instance: Instance;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINERS = new Map<string, (data: Uint8Array) => Promise<Uint8Array>>([
    ['wOFF', woffDecode],
    ['wOF2', woff2Decode],
]);

// --- [MODELS] --------------------------------------------------------------------------

const Outlines = Schema.Literals(['glyf', 'CFF ', 'CFF2']);
const MemberFvars = Schema.Array(Tables.mapFields(Struct.pick(['fvar'])));
class Source extends Schema.Opaque<Source>()(Schema.Struct({ data: Schema.Uint8Array, postscriptName: Schema.OptionFromOptionalKey(Schema.String) })) {}
class Instance extends Schema.Opaque<Instance>()(
    Schema.Struct({
        coordinates: Schema.Array(Schema.Finite)
            .annotate({ description: 'Axis values in fvar order, variations winning per tag' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        variations: Schema.Record(Tag, Schema.Finite)
            .annotate({ description: 'Axis values by tag over selected instance, clamped to axis range, tags the face lacks ignored' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
        size: Schema.OptionFromOptionalKey(Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Point size for opsz axis, overrides opsz variation' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    }),
) {}
class Face extends Schema.Class<Face, { readonly brand: unique symbol }>('Face')({
    ...Record.map(Struct.omit(Names.ids, ['prefix']), () => Schema.OptionFromOptionalKey(Schema.String)),
    ...Struct.Record(['unitsPerEm', 'glyphCount', 'codePoints'], Schema.Int),
    outlines: Schema.OptionFromOptionalKey(Outlines),
    embedding: Schema.OptionFromOptionalKey(Schema.Struct({ permission: Schema.Literals(['installable', 'editable', 'preview', 'restricted']), subsetting: Schema.Boolean, outlines: Schema.Boolean })),
    ...Struct.Record(['weight', 'width'], Schema.OptionFromOptionalKey(Schema.Int)),
    monospace: Schema.Boolean,
    metrics: Metrics,
    layout: Layout,
    color: Color,
    axes: Schema.Array(Schema.Struct({ tag: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), ...Struct.Record(['min', 'default', 'max', 'value'], Schema.Finite), hidden: Schema.Boolean })),
    namedInstances: Schema.Array(Schema.Struct({ ...Struct.Record(['style', 'postscriptName'], Schema.OptionFromOptionalKey(Schema.String)), variations: Schema.Record(Schema.String, Schema.Finite) })),
    extenders: Schema.Record(Schema.String, Schema.Array(Schema.Int)),
    font: Schema.instanceOf(Font).pipe(Schema.encodeTo(Schema.optionalKey(Schema.Never), { decode: SchemaGetter.forbidden(() => 'Encoded face omits font data'), encode: SchemaGetter.omit() })),
}) {
    static readonly Instance = Instance;
    static readonly Source = Source;
    static readonly #opened = MutableHashMap.empty<Identity, WeakRef<Face>>();
    static readonly #loading = MutableHashMap.empty<Identity, Deferred.Deferred<Face, TypographyError | Unmatched | Schema.SchemaError>>();
    static readonly #released = new FinalizationRegistry<Identity>((identity) => {
        Option.match(Face.#held(identity), { onNone: () => MutableHashMap.remove(Face.#opened, identity), onSome: Function.constVoid });
    });
    static readonly #held = (identity: Identity) => MutableHashMap.get(Face.#opened, identity).pipe(Option.flatMapNullishOr((opened) => opened.deref()));
    static readonly open = Effect.fn('Face.open')(function* (source: Source, instance: Instance = Instance.make({})) {
        const digest = yield* Digest.Digest;
        const identity: Identity = { digest: yield* digest.digestHex(Digest.sha256, source.data), selection: source.postscriptName, instance };
        return yield* Option.match(Face.#held(identity), { onSome: Effect.succeed, onNone: () => MutableHashMap.get(Face.#loading, identity).pipe(Option.match({ onSome: Deferred.await, onNone: () => Face.#load(identity, source, instance) })) });
    });
    static readonly #load = (identity: Identity, source: Source, instance: Instance) =>
        Effect.uninterruptibleMask((restore) =>
            Effect.gen(function* () {
                const deferred = Deferred.makeUnsafe<Face, TypographyError | Unmatched | Schema.SchemaError>();
                MutableHashMap.set(Face.#loading, identity, deferred);
                const exit = yield* Effect.exit(restore(Face.#read(source, instance)));
                MutableHashMap.remove(Face.#loading, identity);
                Exit.match(exit, {
                    onFailure: Function.constVoid,
                    onSuccess: (face) => {
                        MutableHashMap.set(Face.#opened, identity, new WeakRef(face));
                        Face.#released.register(face, identity);
                    },
                });
                yield* Deferred.done(deferred, exit);
                return yield* exit;
            }),
        );
    static readonly #read = Effect.fnUntraced(function* (source: Source, instance: Instance) {
        const subject = Option.getOrElse(source.postscriptName, () => 'default face');
        const data = yield* Option.match(Option.fromUndefinedOr(CONTAINERS.get(String.fromCodePoint(...source.data.subarray(0, 4)))), {
            onNone: () => Effect.succeed(source.data),
            onSome: (decode) => Effect.tryPromise({ try: () => decode(source.data), catch: TypographyError.unreadable(subject) }),
        });
        const raw = yield* Effect.try({ try: () => create(data), catch: TypographyError.unreadable(subject) });
        const container = yield* Tables.snapshot(raw, ['type', 'fonts'], subject).pipe(Effect.flatMap((snap) => Schema.decodeUnknownEffect(Tables.Container)(snap, { errors: 'all' })));
        const fonts = Match.value(container).pipe(
            Match.when({ type: 'TTF' }, () => [raw]),
            Match.orElse((collection) => collection.fonts),
        );
        const blob = new Blob(data);
        const fvars = yield* Effect.forEach(fonts, (sfnt) => Tables.snapshot(sfnt, ['fvar'], subject)).pipe(Effect.flatMap((rawFvars) => Schema.decodeUnknownEffect(MemberFvars)(rawFvars, { errors: 'all' })));
        const members = Array.zip(fonts, fvars).map(([sfnt, { fvar }], index) => Member.of(blob, { sfnt, instances: fvar.instance, index }));
        const rows = members.flatMap(Struct.get('rows'));
        const namedRow = Option.flatMap(source.postscriptName, (wanted) => Array.findFirst(rows, flow(Struct.get('keys'), Array.containsWith(Query.default.equivalence)(wanted))));
        const { member, variations } = yield* Option.match(source.postscriptName, {
            onNone: () => Unmatched.single(members, { subject: 'face in collection', names: ({ base, index }) => [Option.getOrElse(base.names.postscriptName, Function.constant(`face ${index}`))] }).pipe(Effect.map((single) => ({ member: single, variations: single.base.variations }))),
            onSome: (wanted) =>
                Effect.fromOption(namedRow).pipe(
                    Effect.catch(() => Member.generated(members, wanted)),
                    Effect.mapError(() => Unmatched.of({ subject: 'face or instance', query: source.postscriptName, candidates: Array.getSomes(rows.map(flow(Struct.get('names'), Struct.get('postscriptName')))) })),
                ),
        });
        const tables = yield* Tables.snapshot(member.sfnt, Struct.keys(Tables.fields), subject).pipe(Effect.flatMap((rawTables) => Schema.decodeUnknownEffect(Tables)(rawTables, { errors: 'all' })));
        const requested = { ...variations, ...Record.fromEntries(Array.zip(Array.map(member.axisInfos, Struct.get('tag')), instance.coordinates)), ...instance.variations, ...Record.getSomes({ opsz: instance.size }) };
        const axes = member.axisInfos.map(({ tag, nameId, flags, min, default: fallback, max }) => {
            const value = Record.get(requested, tag).pipe(Option.getOrElse(Function.constant(fallback)), Number.clamp({ minimum: min, maximum: max }));
            return { tag, name: member.names.findById(nameId), min, default: fallback, max, value, hidden: (flags & AxisFlags.HIDDEN) !== 0 };
        });
        const rounded = Record.fromIterableWith(axes, ({ tag, value }) => [tag, Names.spelled(value)]);
        const moved = axes.filter(({ value, default: fallback }) => Names.spelled(value) !== Names.spelled(fallback));
        const matched = Array.findFirst([...Option.toArray(namedRow), member.base, ...member.namedInstances], (row) => Equal.equals(Record.map(row.variations, Names.spelled), rounded));
        const identity = yield* Option.match(matched, {
            onNone: () => Effect.map(member.names.generated(Record.fromIterableWith(moved, ({ tag, value }) => [tag, value])), (postscriptName) => ({ postscriptName, fullName: Option.none<string>(), style: Option.none<string>() })),
            onSome: (row) => Effect.succeed(row.names),
        });
        const font = new Font(member.handle);
        font.setVariations(axes.map(({ tag, value }) => new Variation(tag, value)));
        return Face.make({
            ...identity,
            family: member.names.find('family'),
            version: member.names.find('version'),
            unitsPerEm: member.handle.upem,
            glyphCount: tables.numGlyphs,
            codePoints: member.handle.collectUnicodes().length,
            outlines: Array.findFirst(Outlines.literals, (tag) => Option.exists(Record.get(tables.directory.tables, tag), ({ length }) => length > 0)),
            embedding: Option.map(tables['OS/2'], ({ fsType: { noEmbedding, viewOnly, editable, noSubsetting, bitmapOnly } }) => ({
                permission: Option.match(Record.findFirst({ editable, preview: viewOnly, restricted: noEmbedding }, Function.identity), { onNone: () => 'installable' as const, onSome: ([p]) => p }),
                subsetting: !noSubsetting,
                outlines: !bitmapOnly,
            })),
            ...Record.map({ weight: 'usWeightClass', width: 'usWidthClass' } as const, (field) => Option.map(tables['OS/2'], Struct.get(field))),
            monospace: tables.post.isFixedPitch,
            metrics: Metrics.of({ font, tables, axes }),
            layout: yield* Layout.of(member, tables),
            color: Color.of(member),
            axes,
            namedInstances: member.namedInstances.map((row) => ({ style: row.names.style, postscriptName: row.names.postscriptName, variations: row.variations })),
            extenders: Record.fromIterableWith(tables.JSTF.scriptList, ({ tag, script }) => [tag, Option.getOrElse(script.extenderGlyphs, Array.empty<number>)]),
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
    get em() {
        return (units: number) => units / this.unitsPerEm;
    }
    get name() {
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
    sizeRatio(other: Face, metric: { readonly [K in keyof Metrics]: Metrics[K] extends Option.Option<number> ? K : never }[keyof Metrics], codePoint: number) {
        return Option.map(Option.all([this.height(codePoint), Option.filter(other.metrics[metric], Number.isGreaterThan(0))]), ([own, matched]) => own / matched);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Face };
