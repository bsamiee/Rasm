import { Array, Effect, Function, Number, Option, Order, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction, Feature, GlyphClass, GlyphFlag, type GlyphPosition, otTagToLanguage, otTagToScript, shape } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { Tag } from '#/font/tag';
import { BidiInfo } from '#/shaping/bidi';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = TextStyle.make({});
const BUFFERS = new Map<'shared', Buffer>();
const ASCII = /^[\u{20}-\u{7E}]+$/u;
const BOUNDS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });
const GLYPH_FLAG_NAMES = Struct.keys(Struct.omit(GlyphFlag, ['DEFINED']));
const GLYPH_CLASS_BY_VALUE = new Map(Record.toEntries(GlyphClass).map(([name, value]) => [value, name] as const));
const GLYPH_FLAGS_BY_MASK = Array.makeBy(GlyphFlag.DEFINED + 1, (mask) => GLYPH_FLAG_NAMES.filter((flag) => (mask & GlyphFlag[flag]) !== 0));

// --- [MODELS] --------------------------------------------------------------------------

const FeatureString = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(Feature), {
        decode: SchemaGetter.transformEffect((given: string, options) => Option.fromUndefinedOr(ASCII.test(given) ? Feature.fromString(given) : undefined).pipe(Effect.fromOption(() => new SchemaIssue.InvalidValue({ expected: 'a HarfBuzz feature string' }, given, options)))),
        encode: SchemaGetter.String(),
    }),
);
const optional = <S extends Schema.Top>(schema: S, description: string) => Schema.OptionFromOptionalKey(schema).pipe(Schema.annotateEncoded({ description }), Schema.withConstructorDefault(Effect.succeedNone));
class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        text: Schema.String,
        item: optional(Span, 'UTF-16 range shaped, end exclusive, surrounding text as context, whole text when absent'),
        features: Schema.Array(FeatureString)
            .annotate({ description: 'HarfBuzz features (tag, -tag, tag=value, tag[start:end] in UTF-16 offsets) after style features' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        kerns: Schema.Array(Schema.Struct({ index: Schema.Natural, length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)), kerning: Schema.Finite, stated: Schema.Finite.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), baselineShift: Schema.Finite })).pipe(
            Schema.withDecodingDefaultKey(Effect.succeed([])),
            Schema.withConstructorDefault(Effect.succeed([])),
        ),
        language: optional(Tag, 'layout.languageSystems language (SRB, TRK), script default when absent'),
        script: optional(Tag, 'layout.languageSystems script (cyrl, arab), detected from text when absent'),
        direction: TextStyle.fields.direction.schema.pipe(Schema.annotateEncoded({ description: 'Run direction in place of script direction and line bidi levels' }), Schema.withConstructorDefault(Effect.succeedNone)),
        vertical: Schema.Boolean.annotate({ description: 'Top to bottom in place of direction with vert' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
        clusterLevel: Schema.Literals(Struct.keys(Struct.omit(ClusterLevel, ['DEFAULT']))).pipe(Schema.withDecodingDefaultKey(Effect.succeed('MONOTONE_CHARACTERS')), Schema.withConstructorDefault(Effect.succeed('MONOTONE_CHARACTERS' as const))),
        flags: Schema.UniqueArray(Schema.Literals(Struct.keys(Struct.omit(BufferFlag, ['DEFAULT', 'DEFINED'])))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    }),
) {}
class ShapedText extends Schema.Class<ShapedText, { readonly brand: unique symbol }>('ShapedText')({
    text: Schema.String,
    glyphs: Schema.Array(
        Schema.Struct({
            ...Struct.Record(['glyph', 'cluster'], Schema.Int),
            ...Struct.Record(['xAdvance', 'yAdvance', 'xOffset', 'yOffset'], Schema.Finite),
            extents: Schema.OptionFromOptionalKey(Schema.Struct(Struct.Record(['xBearing', 'yBearing', 'width', 'height'], Schema.Finite))),
            scale: Schema.Finite,
            class: Schema.Literals(Struct.keys(GlyphClass)),
            flags: Schema.Array(Schema.Literals(GLYPH_FLAG_NAMES)),
        }),
    ),
    missing: Schema.Array(Schema.String),
}) {
    static readonly Run = Run;
    static readonly enclose = (boxes: readonly Record.ReadonlyRecord<'minX' | 'minY' | 'maxX' | 'maxY', number>[]) => Option.map(Option.liftPredicate(boxes, Array.isReadonlyArrayNonEmpty), BOUNDS.combineAll);
    static readonly formatDigits = (run: Run, style: TextStyle): Run =>
        Option.match(style.numberingSystem, {
            onNone: () => run,
            onSome: () => {
                const { text, offset } = style.formatDigits(run.text);
                return {
                    ...run,
                    text,
                    item: Option.map(run.item, (span) => Span.make({ start: offset(span.start), end: offset(span.end) })),
                    features: run.features.map((feature) => new Feature(feature.tag, feature.value, offset(feature.start), offset(feature.end))),
                    kerns: run.kerns.map(({ index, length, ...row }) => ({ ...row, index: offset(index), length: offset(index + length) - offset(index) })),
                };
            },
        });
    static readonly of = ({ font, em }: Pick<Face, 'font' | 'em'>, run: Run, style = UNSTYLED) => {
        const { text, kerns, direction, vertical, span, characters, infos, positions } = position({ font }, run, style);
        const unmapped = new Set(infos.filter(({ codepoint }) => codepoint === 0).map(Struct.get('cluster')));
        const shaped = Array.zipWith(infos, positions, (info, placed) => ({
            glyph: info.codepoint,
            cluster: info.cluster,
            ...Record.map(placed, em),
            extents: Option.map(Option.fromUndefinedOr(font.glyphExtents(info.codepoint)), Record.map(em)),
            scale: 1,
            class: GLYPH_CLASS_BY_VALUE.get(font.face.getGlyphClass(info.codepoint)) ?? 'UNCLASSIFIED',
            flags: Array.getUnsafe(GLYPH_FLAGS_BY_MASK, info.flags & GlyphFlag.DEFINED),
        }));
        const [first, last] = [infos.at(0)?.cluster ?? 0, infos.at(-1)?.cluster ?? 0];
        const backward = !vertical && Option.match(direction, { onSome: (given) => given === 'RTL', onNone: () => (first === last ? BidiInfo.resolve(span.slice(text), Option.none()).base === 'RTL' : first > last) });
        const marked = Option.liftPredicate(style.marks, (marks) => marks.x !== 0 || marks.y !== 0).pipe(
            Option.match({
                onNone: () => shaped,
                onSome: (marks) => {
                    const bases = new Map(
                        shaped
                            .toReversed()
                            .filter((glyph) => glyph.class !== 'MARK')
                            .map(({ cluster, yOffset, extents }) => [cluster, Option.map(extents, (raw) => yOffset + raw.yBearing + raw.height / 2)] as const),
                    );
                    const [, nearest] = Array.mapAccum(Array.dedupe(shaped.map(Struct.get('cluster'))).toSorted(Order.Number), Option.none<number>(), (current, cluster) => {
                        const next = bases.get(cluster) ?? current;
                        return [next, [cluster, next] as const] as const;
                    });
                    const centers = new Map(nearest);
                    return shaped.map((glyph) => {
                        const sign = Option.exists(Option.all([glyph.extents, centers.get(glyph.cluster) ?? Option.none()]), ([own, base]) => glyph.yOffset + own.yBearing + own.height / 2 < base) ? -1 : 1;
                        return glyph.class === 'MARK' ? { ...glyph, xOffset: glyph.xOffset + marks.x, yOffset: glyph.yOffset + sign * marks.y } : glyph;
                    });
                },
            }),
        );
        const glyphs = Option.liftPredicate(kerns, Array.isReadonlyArrayNonEmpty).pipe(
            Option.match({
                onNone: () => marked,
                onSome: () => {
                    const indexed = marked.map(({ cluster }, at) => ({ cluster, at }));
                    const ordered = Array.sortWith(backward ? indexed.toReversed() : indexed, Struct.get('cluster'), Order.Number);
                    const trailing = new Map(
                        Array.window([...ordered, { cluster: span.end, at: -1 }], 2)
                            .filter(([own, next]) => next.cluster > own.cluster)
                            .map(([own, next]) => [next.cluster, own.at] as const),
                    );
                    const advances = new Map(Array.filterMap(kerns, ({ index, kerning, stated }) => Option.match(Option.fromUndefinedOr(trailing.get(index)), { onNone: () => Result.failVoid, onSome: (at) => Result.succeed([at, kerning - (span.contains(index) ? stated : 0)] as const) })));
                    const shifts = new Map(kerns.flatMap(({ index, length, baselineShift }) => Array.cartesian(Array.range(index, index + length - 1), [baselineShift])));
                    return marked.map((glyph, at) => {
                        const advance = advances.get(at) ?? 0;
                        return { ...glyph, xAdvance: glyph.xAdvance + advance, xOffset: glyph.xOffset + (backward ? advance : 0), yOffset: glyph.yOffset + (shifts.get(glyph.cluster) ?? 0) };
                    });
                },
            }),
        );
        return ShapedText.make({ text, glyphs, missing: Array.dedupe(characters.filter(({ cluster }) => unmapped.has(cluster)).map(({ codepoint }) => String.fromCodePoint(codepoint))) });
    };
    static readonly measureKerning = (face: Pick<Face, 'font' | 'em'>, run: Run) => {
        const kerned = position(face, run, UNSTYLED);
        const unkerned = position(face, { ...run, features: [...run.features, new Feature('kern', 0)] }, UNSTYLED);
        const owners = Map.groupBy(kerned.infos.keys(), (at) => Array.getUnsafe(kerned.infos, at).cluster);
        const edges = (span: Span) =>
            span.length === 0
                ? Option.none()
                : Option.map(
                      Option.liftPredicate(
                          Array.range(span.start, span.end - 1).flatMap((offset) => owners.get(offset) ?? []),
                          Array.isArrayNonEmpty,
                      ),
                      (held) => ({ first: Array.min(held, Order.Number), last: Array.max(held, Order.Number) }),
                  );
        return (preceding: Span, following: Span) =>
            edges(preceding).pipe(
                Option.zipWith(edges(following), (own, next) => {
                    const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                    return face.em(positionShift(kerned.positions, left, right) - positionShift(unkerned.positions, left, right));
                }),
                Option.getOrElse(() => 0),
            );
    };

    get advance() {
        return Math.hypot(Math.sumPrecise(this.glyphs.map(Struct.get('xAdvance'))), Math.sumPrecise(this.glyphs.map(Struct.get('yAdvance'))));
    }
    get extents() {
        const [, placed] = Array.mapAccum(
            this.glyphs,
            { x: 0, y: 0 },
            ({ x, y }, glyph) =>
                [
                    { x: x + glyph.xAdvance, y: y + glyph.yAdvance },
                    { x, y, glyph },
                ] as const,
        );
        return ShapedText.enclose(
            Array.getSomes(
                placed.map(({ x, y, glyph: { xOffset, yOffset, extents } }) =>
                    extents.pipe(
                        Option.filter((raw) => raw.width !== 0 || raw.height !== 0),
                        Option.map((raw) => {
                            const [left, top] = [x + xOffset + raw.xBearing, y + yOffset + raw.yBearing];
                            return { minX: Math.min(left, left + raw.width), minY: Math.min(top, top + raw.height), maxX: Math.max(left, left + raw.width), maxY: Math.max(top, top + raw.height) };
                        }),
                    ),
                ),
            ),
        );
    }
    padExtents({ x, y }: { readonly x: number; readonly y: number }) {
        return Option.map(this.extents, ({ minX, minY, maxX, maxY }) => ({ minX: minX - x, minY: minY - y, maxX: maxX + x, maxY: maxY + y }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const positionShift = (positions: readonly GlyphPosition[], from: number, to: number) => Number.sumAll(positions.slice(from, to).map(Struct.get('xAdvance'))) + Array.getUnsafe(positions, to).xOffset - Array.getUnsafe(positions, from).xOffset;
const position = ({ font }: Pick<Face, 'font'>, run: Run, style: TextStyle) => {
    const formatted = ShapedText.formatDigits(run, style);
    const { text, item, features, language, script, direction, vertical, clusterLevel, flags } = formatted;
    const span = Option.getOrElse(item, () => Span.of(text));
    const buffer = BUFFERS.getOrInsertComputed('shared', () => new Buffer());
    buffer.reset();
    buffer.addText(text, span.start, span.length);
    buffer.setClusterLevel(ClusterLevel[clusterLevel]);
    buffer.setFlags(Number.sumAll(Array.map(flags, (flag) => BufferFlag[flag])));
    Option.filter(language, (tag) => tag.toLowerCase() !== 'dflt').pipe(
        Option.map(otTagToLanguage),
        Option.filter((lang) => lang.length > 0),
        Option.match({ onNone: Function.constVoid, onSome: (lang) => buffer.setLanguage(lang) }),
    );
    Option.filter(script, (tag) => tag.toLowerCase() !== 'dflt').pipe(
        Option.map(otTagToScript),
        Option.filter((iso) => iso !== '\0\0\0\0'),
        Option.match({ onNone: Function.constVoid, onSome: (iso) => buffer.setScript(iso) }),
    );
    Option.match(vertical ? Option.some('TTB' as const) : direction, { onNone: Function.constVoid, onSome: (key) => buffer.setDirection(Direction[key]) });
    buffer.guessSegmentProperties();
    const characters = buffer.getGlyphInfos();
    shape(font, buffer, [...Record.collect(style.features, (tag, value) => new Feature(tag, value)), ...features]);
    return { ...formatted, span, characters, infos: buffer.getGlyphInfos(), positions: buffer.getGlyphPositions() };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
