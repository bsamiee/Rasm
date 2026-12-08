import { Array, Effect, Function, Number, Option, Order, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction, Feature, GlyphClass, GlyphFlag, type GlyphPosition, shape } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';
import { BidiInfo } from '#/text/bidi';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = CharacterStyle.make({});
const BUFFER = new Buffer();
const ASCII = /^[\u{20}-\u{7E}]+$/u;
const BOUNDS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });
const KERNING = { metrics: [], optical: [], none: [new Feature('kern', 0)] } as const satisfies Record<CharacterStyle['kerning'], readonly Feature[]>;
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
const optional = <S extends Schema.Top>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));
class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        text: Schema.String,
        item: optional(Span),
        features: Schema.Array(FeatureString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        kerns: Schema.Array(Schema.Struct({ index: Schema.Natural, length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)), kerning: Schema.Finite, stated: Schema.Finite.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), baselineShift: Schema.Finite })).pipe(
            Schema.withDecodingDefaultKey(Effect.succeed([])),
            Schema.withConstructorDefault(Effect.succeed([])),
        ),
        script: optional(ScriptRun.fields.code),
        direction: CharacterStyle.fields.direction,
        vertical: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
        clusterLevel: Schema.Literals(Struct.keys(Struct.omit(ClusterLevel, ['DEFAULT']))).pipe(Schema.withDecodingDefaultKey(Effect.succeed('MONOTONE_CHARACTERS')), Schema.withConstructorDefault(Effect.succeed('MONOTONE_CHARACTERS' as const))),
        flags: Schema.UniqueArray(Schema.Literals(Struct.keys(Struct.omit(BufferFlag, ['DEFAULT', 'DEFINED'])))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    }),
) {}
class ShapedText extends Schema.Class<ShapedText, { readonly brand: unique symbol }>('ShapedText')({
    text: Schema.String,
    span: Span,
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
    static readonly formatDigits = (run: Run, style: CharacterStyle): Run =>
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
    static readonly of = (face: Pick<Face, 'font' | 'em'>, run: Run, style = UNSTYLED) => {
        const { text, span, kerns, direction, vertical, tracked, characters, infos, positions } = position(face, run, style);
        const scaled = (units: number) => face.em(units) * style.size;
        const unmapped = new Set(infos.filter(({ codepoint }) => codepoint === 0).map(Struct.get('cluster')));
        const shaped = Array.zipWith(infos, positions, (info, placed) => ({
            glyph: info.codepoint,
            cluster: info.cluster,
            ...Record.map(placed, scaled),
            extents: Option.map(Option.fromUndefinedOr(face.font.glyphExtents(info.codepoint)), Record.map(scaled)),
            scale: 1,
            class: GLYPH_CLASS_BY_VALUE.get(face.font.face.getGlyphClass(info.codepoint)) ?? 'UNCLASSIFIED',
            flags: Array.getUnsafe(GLYPH_FLAGS_BY_MASK, info.flags & GlyphFlag.DEFINED),
        }));
        const marked = Option.liftPredicate(style.marks, ({ x, y }) => x !== 0 || y !== 0).pipe(
            Option.match({
                onNone: () => shaped,
                onSome: ({ x, y }) => {
                    const bases = new Map(
                        shaped
                            .toReversed()
                            .filter((glyph) => glyph.class !== 'MARK')
                            .map(({ cluster, yOffset, extents }) => [cluster, Option.map(extents, (box) => yOffset + box.yBearing + box.height / 2)] as const),
                    );
                    const [, nearest] = Array.mapAccum(Array.dedupe(shaped.map(Struct.get('cluster'))).toSorted(Order.Number), Option.none<number>(), (current, cluster) => {
                        const center = bases.get(cluster) ?? current;
                        return [center, [cluster, center] as const] as const;
                    });
                    const centers = new Map(nearest);
                    return shaped.map((glyph) => {
                        const below = Option.exists(Option.all([glyph.extents, centers.get(glyph.cluster) ?? Option.none()]), ([own, base]) => glyph.yOffset + own.yBearing + own.height / 2 < base);
                        return glyph.class === 'MARK' ? { ...glyph, xOffset: glyph.xOffset + x * style.size, yOffset: glyph.yOffset + (below ? -y : y) * style.size } : glyph;
                    });
                },
            }),
        );
        const spacing = [...kerns.map(({ index, kerning, stated }) => [index, kerning - (span.contains(index) ? stated : 0)] as const), ...tracked.flatMap((within) => Span.graphemes(text, within).map(({ end }) => [end, style.tracking] as const))];
        const glyphs = Option.liftPredicate(spacing, Array.isReadonlyArrayNonEmpty).pipe(
            Option.match({
                onNone: () => marked,
                onSome: (rows) => {
                    const [first, last] = [infos.at(0)?.cluster ?? 0, infos.at(-1)?.cluster ?? 0];
                    const backward = !vertical && Option.match(direction, { onSome: (given) => given === 'RTL', onNone: () => (first === last ? BidiInfo.of(span.slice(text), Option.none()).base() === 'RTL' : first > last) });
                    const indexed = marked.map(({ cluster }, at) => ({ cluster, at }));
                    const trailing = new Map(
                        Array.window([...Array.sortWith(backward ? indexed.toReversed() : indexed, Struct.get('cluster'), Order.Number), { cluster: span.end, at: -1 }], 2)
                            .filter(([own, next]) => next.cluster > own.cluster)
                            .map(([own, next]) => [next.cluster, own.at] as const),
                    );
                    const added = Map.groupBy(
                        Array.filterMap(rows, ([index, em]) => Option.match(Option.fromUndefinedOr(trailing.get(index)), { onNone: () => Result.failVoid, onSome: (at) => Result.succeed({ at, em }) })),
                        Struct.get('at'),
                    );
                    const shifts = new Map(kerns.flatMap(({ index, length, baselineShift }) => Array.makeBy(length, (step) => [index + step, baselineShift * style.size] as const)));
                    return marked.map((glyph, at) => {
                        const advance = Math.sumPrecise((added.get(at) ?? []).map(Struct.get('em'))) * style.size;
                        const shift = shifts.get(glyph.cluster) ?? 0;
                        return vertical ? { ...glyph, yAdvance: glyph.yAdvance - advance, xOffset: glyph.xOffset + shift } : { ...glyph, xAdvance: glyph.xAdvance + advance, xOffset: glyph.xOffset + (backward ? advance : 0), yOffset: glyph.yOffset + shift };
                    });
                },
            }),
        );
        return ShapedText.make({ text, span, glyphs, missing: Array.dedupe(characters.filter(({ cluster }) => unmapped.has(cluster)).map(({ codepoint }) => String.fromCodePoint(codepoint))) });
    };
    static readonly measureKerning = (face: Pick<Face, 'font' | 'em'>, run: Run, style = UNSTYLED) => {
        const kerned = position(face, run, style);
        const unkerned = position(face, { ...run, features: [...run.features, ...KERNING.none] }, style);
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
                    return face.em(positionShift(kerned.positions, left, right) - positionShift(unkerned.positions, left, right)) * style.size;
                }),
                Option.getOrElse(() => 0),
            );
    };

    advance() {
        return Math.hypot(Math.sumPrecise(this.glyphs.map(Struct.get('xAdvance'))), Math.sumPrecise(this.glyphs.map(Struct.get('yAdvance'))));
    }
    extents() {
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
                        Option.filter((box) => box.width !== 0 || box.height !== 0),
                        Option.map((box) => {
                            const [left, top] = [x + xOffset + box.xBearing, y + yOffset + box.yBearing];
                            return { minX: Math.min(left, left + box.width), minY: Math.min(top, top + box.height), maxX: Math.max(left, left + box.width), maxY: Math.max(top, top + box.height) };
                        }),
                    ),
                ),
            ),
        );
    }
    padExtents({ x, y }: { readonly x: number; readonly y: number }) {
        return Option.map(this.extents(), ({ minX, minY, maxX, maxY }) => ({ minX: minX - x, minY: minY - y, maxX: maxX + x, maxY: maxY + y }));
    }
    unsafe(cluster: number) {
        const held = this.glyphs.filter((glyph) => glyph.cluster === cluster);
        return cluster > this.span.start && cluster < this.span.end && (Array.isReadonlyArrayEmpty(held) || held.some(({ flags }) => flags.includes('UNSAFE_TO_BREAK')));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const positionShift = (positions: readonly GlyphPosition[], from: number, to: number) => Number.sumAll(positions.slice(from, to).map(Struct.get('xAdvance'))) + Array.getUnsafe(positions, to).xOffset - Array.getUnsafe(positions, from).xOffset;
const position = ({ font }: Pick<Face, 'font'>, run: Run, style: CharacterStyle) => {
    const formatted = ShapedText.formatDigits(run, style);
    const { text, item, features, script, vertical, clusterLevel, flags } = formatted;
    const span = Option.getOrElse(item, () => Span.of(text));
    const direction = Option.orElse(formatted.direction, () => style.direction);
    const tracked =
        style.tracking === 0
            ? []
            : ScriptRun.of(text, span)
                  .filter(({ spacing }) => spacing !== 'cursive')
                  .map(Struct.get('span'));
    BUFFER.reset();
    BUFFER.addText(text, span.start, span.length);
    BUFFER.setClusterLevel(ClusterLevel[clusterLevel]);
    BUFFER.setFlags(Number.sumAll(flags.map((flag) => BufferFlag[flag])));
    Option.match(style.language, { onNone: Function.constVoid, onSome: (language) => BUFFER.setLanguage(language) });
    Option.match(script, { onNone: Function.constVoid, onSome: (code) => BUFFER.setScript(code) });
    Option.match(vertical ? Option.some('TTB' as const) : direction, { onNone: Function.constVoid, onSome: (key) => BUFFER.setDirection(Direction[key]) });
    BUFFER.guessSegmentProperties();
    const characters = BUFFER.getGlyphInfos();
    shape(font, BUFFER, [...KERNING[style.kerning], ...tracked.flatMap(({ start, end }) => ['liga', 'clig'].map((tag) => new Feature(tag, 0, start, end))), ...Record.collect(style.features, (tag, value) => new Feature(tag, value)), ...features]);
    return { ...formatted, span, direction, tracked, characters, infos: BUFFER.getGlyphInfos(), positions: BUFFER.getGlyphPositions() };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
