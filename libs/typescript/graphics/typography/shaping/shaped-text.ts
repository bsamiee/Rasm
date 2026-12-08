import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Function, Number, Option, Order, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction as HarfBuzzDirection, Feature, type Font, GlyphClass, GlyphFlag, type GlyphPosition, shape } from 'harfbuzzjs';
import { CodePointSetData, GeneralCategory } from 'icu';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = CharacterStyle.make({});
const BUFFER = new Buffer();
const ASCII = /^[\u{20}-\u{7E}]+$/u;
const INVISIBLE = /^\p{Cf}+$/u;
const IGNORABLE = CodePointSetData.createDefaultIgnorableCodePoint();
const UNKERNED = Record.collect(CharacterStyle.make({ kerning: 'none' }).resolveFeatures(false), (tag, value) => new Feature(tag, value));
const GLYPH_FLAG_NAMES = Struct.keys(Struct.omit(GlyphFlag, ['DEFINED']));
const GLYPH_CLASSES = Array.sortWith(Struct.keys(GlyphClass), (name) => GlyphClass[name], Order.Number);
const GLYPH_FLAGS_BY_MASK = Array.makeBy(GlyphFlag.DEFINED + 1, (mask) => GLYPH_FLAG_NAMES.filter((flag) => (mask & GlyphFlag[flag]) !== 0));
const PRECISE = Function.memoize((font: Font) => {
    const units = font.face.upem * 2 ** Math.ceil(-Math.log2(Path.Tolerance.binary32(font.face.upem)));
    const scaled = font.subFont();
    scaled.setScale(units, units);
    return { font: scaled, em: (value: number) => value / units };
});
const CLASSIFIED = Function.memoize((face: Font['face']) => {
    const table = face.referenceTable('GDEF');
    return table !== undefined && table.byteLength >= 6 && new DataView(table.buffer, table.byteOffset, table.byteLength).getUint16(4) !== 0;
});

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
    size: CharacterStyle.fields.size,
    direction: Schema.Literals(Struct.keys(Struct.omit(HarfBuzzDirection, ['INVALID', 'BTT']))),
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
    static readonly of = (face: Pick<Face, 'font'>, run: Run, style = UNSTYLED) => {
        const { text, span, kerns, direction, vertical, scripts, characters, infos, positions, precise } = position(face, run, style);
        const scaled = (units: number) => precise.em(units) * style.size;
        const starts = new Set(infos.map(Struct.get('cluster')));
        const unmapped = new Set(infos.filter(({ codepoint }) => codepoint === 0).map(Struct.get('cluster')));
        const marks = CLASSIFIED(face.font.face) ? Option.none() : Option.some(new Set(characters.filter(({ codepoint }) => GeneralCategory.forChar(codepoint) === GeneralCategory.NonspacingMark && !IGNORABLE.contains(codepoint)).map(Struct.get('cluster'))));
        const shaped = Array.zipWith(infos, positions, (info, placed) => ({
            glyph: info.codepoint,
            cluster: info.cluster,
            ...Record.map(placed, scaled),
            extents: Option.map(Option.fromUndefinedOr(precise.font.glyphExtents(info.codepoint)), Record.map(scaled)),
            scale: 1,
            class: Option.match(marks, { onNone: () => Array.getUnsafe(GLYPH_CLASSES, face.font.face.getGlyphClass(info.codepoint)), onSome: (held) => (held.has(info.cluster) ? ('MARK' as const) : ('BASE_GLYPH' as const)) }),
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
        const [first, last] = [infos.at(0)?.cluster ?? 0, infos.at(-1)?.cluster ?? 0];
        const ordered = Option.liftPredicate(first > last ? ('RTL' as const) : ('LTR' as const), () => first !== last);
        const separator = (unit: Span) => CharacterStyle.separators.has(text.codePointAt(unit.start) ?? 0);
        const tracking = scripts.flatMap(({ span: within, spacing }) => Span.graphemes(text, within).filter((unit) => !INVISIBLE.test(unit.slice(text)) && (spacing !== 'cursive' || separator(unit))));
        const words = style.wordSpacing === 0 ? [] : Span.graphemes(text, span).filter(separator);
        const [, missing] = Array.mapAccum(characters, Option.none<number>(), (owner, { cluster, codepoint }) => {
            const own = starts.has(cluster) ? Option.some(cluster) : owner;
            return [
                own,
                own.pipe(
                    Option.filter((start) => unmapped.has(start)),
                    Option.as(String.fromCodePoint(codepoint)),
                ),
            ] as const;
        });
        const shifts = new Map(kerns.flatMap(({ index, length, baselineShift }) => Array.makeBy(length, (step) => [index + step, baselineShift * style.size] as const)));
        const oriented = {
            span,
            direction: vertical
                ? ('TTB' as const)
                : direction.pipe(
                      Option.orElse(() => ordered),
                      Option.getOrElse(() => BidiInfo.base(span.slice(text))),
                  ),
            glyphs: marked.map((glyph) => (vertical ? { ...glyph, xOffset: glyph.xOffset + (shifts.get(glyph.cluster) ?? 0) } : { ...glyph, yOffset: glyph.yOffset + (shifts.get(glyph.cluster) ?? 0) })),
        };
        return ShapedText.make({
            ...oriented,
            text,
            size: style.size,
            glyphs: spaced(oriented, [...kerns.map(({ index, kerning, stated }) => [index, (kerning - (span.contains(index) ? stated : 0)) * style.size] as const), ...tracking.map(({ end }) => [end, style.tracking * style.size] as const), ...words.map(({ end }) => [end, style.wordSpacing * style.size] as const)]),
            missing: Array.dedupe(Array.getSomes(missing)),
        });
    };
    static readonly measureKerning = (face: Pick<Face, 'font'>, run: Run, style = UNSTYLED) => {
        const kerned = position(face, run, style);
        const unkerned = position(face, { ...run, features: [...run.features, ...UNKERNED] }, style);
        const edges = (span: Span) =>
            Option.map(
                Option.liftPredicate(
                    Array.filterMap(kerned.infos, ({ cluster }, at) => (span.contains(cluster) ? Result.succeed(at) : Result.failVoid)),
                    Array.isArrayNonEmpty,
                ),
                (held) => ({ first: Array.headNonEmpty(held), last: Array.lastNonEmpty(held) }),
            );
        return (preceding: Span, following: Span) =>
            edges(preceding).pipe(
                Option.zipWith(edges(following), (own, next) => {
                    const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                    return kerned.precise.em(positionShift(kerned.positions, left, right) - positionShift(unkerned.positions, left, right)) * style.size;
                }),
                Option.getOrElse(() => 0),
            );
    };

    advance() {
        return Math.sumPrecise(this.glyphs.flatMap(({ xAdvance, yAdvance }) => [xAdvance, -yAdvance]));
    }
    placed(origin: Point) {
        return Array.mapAccum(this.glyphs, origin, (pen, glyph) => [Point.add(pen, Point.of(glyph.xAdvance, glyph.yAdvance)), { ...glyph, pen }] as const)[1];
    }
    extents() {
        return Box.fromPoints(
            this.placed(Point.zero).flatMap(({ pen, xOffset, yOffset, extents }) =>
                Option.toArray(extents)
                    .filter((box) => box.width !== 0 || box.height !== 0)
                    .flatMap((box) => {
                        const corner = Point.of(pen.x + xOffset + box.xBearing, pen.y + yOffset + box.yBearing);
                        return [corner, Point.of(corner.x + box.width, corner.y + box.height)];
                    }),
            ),
        );
    }
    space(rows: Iterable<readonly [offset: number, amount: number]>) {
        return ShapedText.make({ ...this, glyphs: spaced(this, rows) });
    }
    unsafe(cluster: number) {
        const held = this.glyphs.filter((glyph) => glyph.cluster === cluster);
        return cluster > this.span.start && cluster < this.span.end && (Array.isReadonlyArrayEmpty(held) || held.some(({ flags }) => flags.includes('UNSAFE_TO_BREAK')));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const spaced = ({ glyphs, span, direction }: Pick<ShapedText, 'glyphs' | 'span' | 'direction'>, rows: Iterable<readonly [offset: number, amount: number]>) => {
    const indexed = glyphs.map(({ cluster }, at) => ({ cluster, at }));
    const trailing = new Map(
        Array.window([...Array.sortWith(direction === 'TTB' ? indexed : Direction.reorder(direction, indexed), Struct.get('cluster'), Order.Number), { cluster: span.end, at: -1 }], 2)
            .filter(([own, next]) => next.cluster > own.cluster)
            .map(([own, next]) => [next.cluster, own.at] as const),
    );
    const added = Map.groupBy(
        Array.filterMap(rows, ([offset, amount]) => Result.map(Result.fromNullishOr(trailing.get(offset), Function.constVoid), (at) => ({ at, amount }))),
        Struct.get('at'),
    );
    return glyphs.map((glyph, at) => {
        const advance = Math.sumPrecise((added.get(at) ?? []).map(Struct.get('amount')));
        return direction === 'TTB' ? { ...glyph, yAdvance: glyph.yAdvance - advance } : { ...glyph, xAdvance: glyph.xAdvance + advance, xOffset: glyph.xOffset + Direction.toVisual(direction, 0, advance)[0] };
    });
};
const positionShift = (positions: readonly GlyphPosition[], from: number, to: number) => Number.sumAll(positions.slice(from, to).map(Struct.get('xAdvance'))) + Array.getUnsafe(positions, to).xOffset - Array.getUnsafe(positions, from).xOffset;
const position = ({ font }: Pick<Face, 'font'>, run: Run, style: CharacterStyle) => {
    const formatted: Run = Option.match(style.numberingSystem, {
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
    const { text, item, features, script, vertical, clusterLevel, flags } = formatted;
    const span = Option.getOrElse(item, () => Span.of(text));
    const direction = Option.orElse(formatted.direction, () => style.direction);
    const scripts = style.tracking === 0 ? [] : ScriptRun.of(text, span);
    BUFFER.reset();
    BUFFER.addText(text, span.start, span.length);
    BUFFER.setClusterLevel(ClusterLevel[clusterLevel]);
    BUFFER.setFlags(Number.sumAll(flags.map((flag) => BufferFlag[flag])));
    Option.match(style.language, { onNone: Function.constVoid, onSome: (language) => BUFFER.setLanguage(language) });
    Option.match(script, { onNone: Function.constVoid, onSome: (code) => BUFFER.setScript(code) });
    Option.match(vertical ? Option.some('TTB' as const) : direction, { onNone: Function.constVoid, onSome: (key) => BUFFER.setDirection(HarfBuzzDirection[key]) });
    BUFFER.guessSegmentProperties();
    const characters = BUFFER.getGlyphInfos();
    const precise = PRECISE(font);
    precise.font.setPtem(style.size);
    shape(precise.font, BUFFER, [
        ...Record.collect(style.resolveFeatures(false), (tag, value) => new Feature(tag, value)),
        ...scripts.filter(({ spacing }) => spacing !== 'cursive').flatMap(({ span: { start, end } }) => Record.collect(style.resolveFeatures(true), (tag, value) => new Feature(tag, value, start, end))),
        ...features,
    ]);
    return { ...formatted, span, direction, scripts, characters, precise, infos: BUFFER.getGlyphInfos(), positions: BUFFER.getGlyphPositions() };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
