import { Array, Boolean, Effect, Function, Number, Option, Order, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction, Feature, GlyphClass, GlyphFlag, otTagToLanguage, otTagToScript, shape } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { Tag } from '#/font/tag';
import { rewriteText } from '#/text/rewrite';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = TextStyle.make({});
const BUFFER = new Buffer();
const ASCII = /^[\u{20}-\u{7E}]+$/u;
const BOUNDS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });
const GLYPH_FLAG_NAMES = Struct.keys(Struct.omit(GlyphFlag, ['DEFINED']));
const GLYPH_CLASS_BY_VALUE = new Map(Record.toEntries(GlyphClass).map(([name, value]) => [value, name] as const));
const GLYPH_FLAGS_BY_MASK = Array.makeBy(GlyphFlag.DEFINED + 1, (mask) => GLYPH_FLAG_NAMES.filter((flag) => (mask & GlyphFlag[flag]) !== 0));

// --- [MODELS] --------------------------------------------------------------------------

const GlyphFlags = Schema.Literals(GLYPH_FLAG_NAMES);
const GlyphClasses = Schema.Literals(Struct.keys(GlyphClass));
const FeatureString = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(Feature), {
        decode: SchemaGetter.transformEffect((given: string, options) => {
            const parsed = ASCII.test(given) ? Feature.fromString(given) : undefined;
            return parsed === undefined ? Effect.fail(new SchemaIssue.InvalidValue({ expected: 'a HarfBuzz feature string' }, given, options)) : Effect.succeed(parsed);
        }),
        encode: SchemaGetter.String(),
    }),
);
class ShapedText extends Schema.Class<ShapedText, { readonly brand: unique symbol }>('ShapedText')({
    text: Schema.String,
    glyphs: Schema.Array(
        Schema.Struct({
            ...Struct.Record(['glyph', 'cluster'], Schema.Int),
            ...Struct.Record(['xAdvance', 'yAdvance', 'xOffset', 'yOffset'], Schema.Finite),
            extents: Schema.OptionFromOptionalKey(Schema.Struct(Struct.Record(['xBearing', 'yBearing', 'width', 'height'], Schema.Finite))),
            scale: Schema.Finite,
            class: GlyphClasses,
            flags: Schema.Array(GlyphFlags),
        }),
    ),
    missing: Schema.Array(Schema.String),
}) {
    static readonly Run = Schema.Struct({
        text: Schema.String,
        item: Schema.OptionFromOptionalKey(Span).pipe(Schema.annotateEncoded({ description: 'UTF-16 range shaped, end exclusive, surrounding text as context, whole text when absent' }), Schema.withConstructorDefault(Effect.succeedNone)),
        features: Schema.Array(FeatureString)
            .annotate({ description: 'HarfBuzz features (tag, -tag, tag=value, tag[start:end] in UTF-16 offsets) after style features' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        kerns: Schema.Array(
            Schema.Struct({
                index: Schema.Natural,
                length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)),
                kerning: Schema.Finite,
                stated: Schema.Finite.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
                baselineShift: Schema.Finite,
            }),
        ).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        language: Schema.OptionFromOptionalKey(Tag).pipe(Schema.annotateEncoded({ description: 'layout.languageSystems language (SRB, TRK), script default when absent' }), Schema.withConstructorDefault(Effect.succeedNone)),
        script: Schema.OptionFromOptionalKey(Tag).pipe(Schema.annotateEncoded({ description: 'layout.languageSystems script (cyrl, arab), detected from text when absent' }), Schema.withConstructorDefault(Effect.succeedNone)),
        direction: TextStyle.fields.direction.schema.pipe(Schema.annotateEncoded({ description: 'Run direction in place of script direction and line bidi levels' }), Schema.withConstructorDefault(Effect.succeedNone)),
        vertical: Schema.Boolean.annotate({ description: 'Top to bottom in place of direction with vert' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
        clusterLevel: Schema.Literals(Struct.keys(Struct.omit(ClusterLevel, ['DEFAULT']))).pipe(Schema.withDecodingDefaultKey(Effect.succeed('MONOTONE_CHARACTERS')), Schema.withConstructorDefault(Effect.succeed('MONOTONE_CHARACTERS' as const))),
        flags: Schema.UniqueArray(Schema.Literals(Struct.keys(Struct.omit(BufferFlag, ['DEFAULT', 'DEFINED'])))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    });
    static readonly enclose = (boxes: readonly Record.ReadonlyRecord<'minX' | 'minY' | 'maxX' | 'maxY', number>[]) => Option.map(Option.liftPredicate(boxes, Array.isReadonlyArrayNonEmpty), BOUNDS.combineAll);
    static readonly formatDigits = (run: typeof ShapedText.Run.Type, style: TextStyle) =>
        Option.match(style.numberingSystem, {
            onNone: () => run,
            onSome: () => {
                const { text, offset } = rewriteText(run.text, (character) => style.formatDigits(character));
                return {
                    ...run,
                    text,
                    item: Option.map(run.item, ({ start, end: finish }) => Span.make({ start: offset(start), end: offset(finish) })),
                    features: run.features.map(({ tag, value, start, end: finish }) => new Feature(tag, value, offset(start), offset(finish))),
                    kerns: run.kerns.map(({ index, length, ...row }) => ({ ...row, index: offset(index), length: offset(index + length) - offset(index) })),
                };
            },
        });
    static readonly of = ({ font, em }: Pick<Face, 'font' | 'em'>, run: typeof ShapedText.Run.Type, style = UNSTYLED) => {
        const { text, kerns, direction, span, characters, infos, positions } = position({ font }, run, style);
        const unmapped = new Set(infos.filter(({ codepoint }) => codepoint === 0).map(Struct.get('cluster')));
        const shaped = Array.zipWith(infos, positions, ({ codepoint, cluster, flags: glyphFlags }, placed) => ({
            glyph: codepoint,
            cluster,
            ...Record.map(placed, em),
            extents: Option.map(Option.fromUndefinedOr(font.glyphExtents(codepoint)), Record.map(em)),
            scale: 1,
            class: Option.getOrThrow(Option.fromUndefinedOr(GLYPH_CLASS_BY_VALUE.get(font.face.getGlyphClass(codepoint)))),
            flags: Array.getUnsafe(GLYPH_FLAGS_BY_MASK, glyphFlags & GlyphFlag.DEFINED),
        }));
        const backward = Option.match(direction, {
            onNone: () => (infos.at(0)?.cluster ?? 0) > (infos.at(-1)?.cluster ?? 0),
            onSome: (given) => given === 'RTL',
        });
        return ShapedText.make({
            text,
            glyphs: kern(offsetMarks(shaped, style.marks), kerns, span, backward),
            missing: Array.dedupe(characters.filter(({ cluster }) => unmapped.has(cluster)).map(({ codepoint }) => String.fromCodePoint(codepoint))),
        });
    };
    static readonly measureKerning = (face: Pick<Face, 'font' | 'em'>, run: typeof ShapedText.Run.Type) => {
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
        const shift = ({ positions }: typeof kerned, from: number, to: number) => Number.sumAll(positions.slice(from, to).map(Struct.get('xAdvance'))) + Array.getUnsafe(positions, to).xOffset - Array.getUnsafe(positions, from).xOffset;
        return (preceding: Span, following: Span) =>
            edges(preceding).pipe(
                Option.zipWith(edges(following), (own, next) => {
                    const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                    return face.em(shift(kerned, left, right) - shift(unkerned, left, right));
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
            (pen, glyph) =>
                [
                    { x: pen.x + glyph.xAdvance, y: pen.y + glyph.yAdvance },
                    { pen, glyph },
                ] as const,
        );
        const boxes = Array.filterMap(placed, ({ pen, glyph: { xOffset, yOffset, extents } }) =>
            Option.filter(extents, (raw) => raw.width !== 0 || raw.height !== 0).pipe(
                Option.match({
                    onNone: () => Result.failVoid,
                    onSome: (raw) => {
                        const [left, top] = [pen.x + xOffset + raw.xBearing, pen.y + yOffset + raw.yBearing];
                        return Result.succeed({ minX: Math.min(left, left + raw.width), minY: Math.min(top, top + raw.height), maxX: Math.max(left, left + raw.width), maxY: Math.max(top, top + raw.height) });
                    },
                }),
            ),
        );
        return ShapedText.enclose(boxes);
    }

    padExtents({ x, y }: { readonly x: number; readonly y: number }) {
        return Option.map(this.extents, ({ minX, minY, maxX, maxY }) => ({ minX: minX - x, minY: minY - y, maxX: maxX + x, maxY: maxY + y }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const position = ({ font }: Pick<Face, 'font'>, run: typeof ShapedText.Run.Type, style: TextStyle) => {
    const formatted = ShapedText.formatDigits(run, style);
    const { text, item, features, language, script, direction, vertical, clusterLevel, flags } = formatted;
    const span = Option.getOrElse(item, () => Span.of(text));
    BUFFER.reset();
    BUFFER.addText(text, span.start, span.length);
    BUFFER.setClusterLevel(ClusterLevel[clusterLevel]);
    BUFFER.setFlags(Number.sumAll(Array.map(flags, (flag) => BufferFlag[flag])));
    Option.match(language, { onNone: Function.constVoid, onSome: (tag) => BUFFER.setLanguage(otTagToLanguage(tag)) });
    Option.match(script, { onNone: Function.constVoid, onSome: (tag) => BUFFER.setScript(otTagToScript(tag)) });
    Option.match(vertical ? Option.some('TTB' as const) : direction, { onNone: Function.constVoid, onSome: (key) => BUFFER.setDirection(Direction[key]) });
    BUFFER.guessSegmentProperties();
    const characters = BUFFER.getGlyphInfos();
    shape(font, BUFFER, [...Record.collect(style.features, (tag, value) => new Feature(tag, value)), ...features]);
    return { ...formatted, span, characters, infos: BUFFER.getGlyphInfos(), positions: BUFFER.getGlyphPositions() };
};
const offsetMarks = (glyphs: ShapedText['glyphs'], marks: TextStyle['marks']): ShapedText['glyphs'] =>
    Boolean.match(marks.x === 0 && marks.y === 0, {
        onTrue: () => glyphs,
        onFalse: () => {
            const baseByCluster = new Map(
                glyphs
                    .toReversed()
                    .filter((glyph) => glyph.class !== 'MARK')
                    .map(({ cluster, yOffset, extents }) => [cluster, Option.map(extents, (raw) => yOffset + raw.yBearing + raw.height / 2)] as const),
            );
            const clusters = Array.dedupe(glyphs.map(Struct.get('cluster'))).toSorted(Order.Number);
            const [, nearest] = Array.mapAccum(clusters, Option.none<number>(), (current, cluster) => {
                const next = baseByCluster.get(cluster) ?? current;
                return [next, [cluster, next] as const] as const;
            });
            const baseCenterByCluster = new Map(nearest);
            return glyphs.map((glyph) =>
                Boolean.match(glyph.class !== 'MARK', {
                    onTrue: () => glyph,
                    onFalse: () => {
                        const below = Option.exists(Option.all([glyph.extents, baseCenterByCluster.get(glyph.cluster) ?? Option.none()]), ([own, base]) => glyph.yOffset + own.yBearing + own.height / 2 < base);
                        return { ...glyph, xOffset: glyph.xOffset + marks.x, yOffset: glyph.yOffset + (below ? -marks.y : marks.y) };
                    },
                }),
            );
        },
    });
const kern = (glyphs: ShapedText['glyphs'], kerns: (typeof ShapedText.Run.Type)['kerns'], item: Span, backward: boolean): ShapedText['glyphs'] =>
    Boolean.match(Array.isReadonlyArrayEmpty(kerns), {
        onTrue: () => glyphs,
        onFalse: () => {
            const placed = glyphs.map(({ cluster }, at) => ({ cluster, at }));
            const ordered = Array.sortWith(backward ? placed.toReversed() : placed, Struct.get('cluster'), Order.Number);
            const trailing = new Map(
                Array.window([...ordered, { cluster: item.end, at: -1 }], 2)
                    .filter(([own, next]) => next.cluster > own.cluster)
                    .map(([own, next]) => [next.cluster, own.at] as const),
            );
            const advances = new Map(
                Array.filterMap(kerns, ({ index, kerning, stated }) => {
                    const at = trailing.get(index);
                    return at === undefined ? Result.failVoid : Result.succeed([at, kerning - (item.contains(index) ? stated : 0)] as const);
                }),
            );
            const shifts = new Map(kerns.flatMap(({ index, length, baselineShift }) => Array.cartesian(Array.range(index, index + length - 1), [baselineShift])));
            return glyphs.map((glyph, at) => {
                const advance = advances.get(at) ?? 0;
                return { ...glyph, xAdvance: glyph.xAdvance + advance, xOffset: glyph.xOffset + (backward ? advance : 0), yOffset: glyph.yOffset + (shifts.get(glyph.cluster) ?? 0) };
            });
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
