import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Function, Number, Option, Order, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction as HarfBuzzDirection, Feature, type Font, GlyphClass, GlyphFlag, shape } from 'harfbuzzjs';
import { CodePointSetData, GeneralCategory } from 'icu';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Letter = 'lower' | 'upper';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = CharacterStyle.make({});
const BUFFER = new Buffer();
const ASCII = /^[\u{20}-\u{7E}]+$/u;
const INVISIBLE = /^\p{Cf}+$/u;
const IGNORABLE = CodePointSetData.createDefaultIgnorableCodePoint();
const BLANK = CodePointSetData.createWhiteSpace();
const LETTERS = { lower: CodePointSetData.createChangesWhenUppercased(), upper: CodePointSetData.createChangesWhenLowercased() } as const satisfies Record<Letter, CodePointSetData>;
const CAPITALS = Record.map(
    {
        normal: { letters: { lower: false, upper: false }, fallback: Option.none() },
        'small-caps': { letters: { lower: true, upper: false }, fallback: Option.none() },
        'all-small-caps': { letters: { lower: true, upper: true }, fallback: Option.none() },
        'petite-caps': { letters: { lower: true, upper: false }, fallback: Option.some({ caps: 'small-caps', lowered: false }) },
        'all-petite-caps': { letters: { lower: true, upper: true }, fallback: Option.some({ caps: 'all-small-caps', lowered: false }) },
        unicase: { letters: { lower: false, upper: true }, fallback: Option.some({ caps: 'small-caps', lowered: true }) },
        'titling-caps': { letters: { lower: false, upper: false }, fallback: Option.none() },
    } satisfies Record<CharacterStyle['caps'], { readonly letters: Record<Letter, boolean>; readonly fallback: Option.Option<{ readonly caps: CharacterStyle['caps']; readonly lowered: boolean }> }>,
    (row, caps) => ({ ...row, tags: Record.keys(CharacterStyle.make({ caps }).resolveFeatures(false)) }),
);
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
            scale: Point,
            class: Schema.Literals(Struct.keys(GlyphClass)),
            flags: Schema.Array(Schema.Literals(GLYPH_FLAG_NAMES)),
        }),
    ),
    missing: Schema.Array(Schema.String),
}) {
    static readonly Run = Run;
    static readonly of = (face: Pick<Face, 'font' | 'layout' | 'metrics'>, run: Run, style = UNSTYLED) => {
        const { text, span, kerns, direction, vertical, scripts, characters, glyphs } = position(face, run, style);
        const starts = new Set(glyphs.map(Struct.get('cluster')));
        const unmapped = new Set(glyphs.filter(({ glyph }) => glyph === 0).map(Struct.get('cluster')));
        const marks = CLASSIFIED(face.font.face) ? Option.none() : Option.some(new Set(characters.filter(({ codepoint }) => GeneralCategory.forChar(codepoint) === GeneralCategory.NonspacingMark && !IGNORABLE.contains(codepoint)).map(Struct.get('cluster'))));
        const shaped = glyphs.map(({ placed, extents, mask, ...glyph }) => ({
            ...glyph,
            ...Record.map(placed, (em) => em * style.size),
            extents: Option.map(
                extents,
                Record.map((em) => em * style.size),
            ),
            class: Option.match(marks, { onNone: () => Array.getUnsafe(GLYPH_CLASSES, face.font.face.getGlyphClass(glyph.glyph)), onSome: (held) => (held.has(glyph.cluster) ? ('MARK' as const) : ('BASE_GLYPH' as const)) }),
            flags: Array.getUnsafe(GLYPH_FLAGS_BY_MASK, mask & GlyphFlag.DEFINED),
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
        const [first, last] = [glyphs.at(0)?.cluster ?? 0, glyphs.at(-1)?.cluster ?? 0];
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
    static readonly measureKerning = (face: Pick<Face, 'font' | 'layout' | 'metrics'>, run: Run, style = UNSTYLED) => {
        const kerned = position(face, run, style);
        const unkerned = position(face, { ...run, features: [...run.features, ...UNKERNED] }, style);
        const edges = (span: Span) =>
            Option.map(
                Option.liftPredicate(
                    Array.filterMap(kerned.glyphs, ({ cluster }, at) => (span.contains(cluster) ? Result.succeed(at) : Result.failVoid)),
                    Array.isArrayNonEmpty,
                ),
                (held) => ({ first: Array.headNonEmpty(held), last: Array.lastNonEmpty(held) }),
            );
        return (preceding: Span, following: Span) =>
            edges(preceding).pipe(
                Option.zipWith(edges(following), (own, next) => {
                    const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                    return (positionShift(kerned.glyphs, left, right) - positionShift(unkerned.glyphs, left, right)) * style.size;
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
const positionShift = (glyphs: ReturnType<typeof position>['glyphs'], from: number, to: number) => Number.sumAll(glyphs.slice(from, to).map(({ placed }) => placed.xAdvance)) + Array.getUnsafe(glyphs, to).placed.xOffset - Array.getUnsafe(glyphs, from).placed.xOffset;
const position = ({ font, layout, metrics }: Pick<Face, 'font' | 'layout' | 'metrics'>, run: Run, style: CharacterStyle) => {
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
    const owners = style.tracking === 0 && style.caps === 'normal' ? [] : ScriptRun.of(text, span);
    const scripts = style.tracking === 0 ? [] : owners;
    const units = (style.caps === 'normal' ? [] : owners).flatMap((owner) => {
        const supported = (caps: CharacterStyle['caps']) => CAPITALS[caps].tags.every((tag) => layout.supports(tag, owner.code));
        const { letters, fallback } = CAPITALS[style.caps];
        const native = supported(style.caps);
        const standIn = Option.filter(fallback, ({ caps }) => !native && supported(caps));
        const synthesized = !native && Option.isNone(standIn) && style.synthesis.smallCaps === 'auto';
        const lowered = Option.exists(standIn, Struct.get('lowered'));
        const transform = Option.firstSomeOf([Option.liftPredicate('lowercase' as const, () => lowered), Option.liftPredicate('uppercase' as const, () => synthesized)]).pipe(
            Option.map((target) => TextTransform.of(text, [{ span: owner.span, style: { transform: { case: target, fullWidth: false, fullSizeKana: false }, language: style.language } }])),
        );
        return Span.graphemes(text, owner.span).map((unit) => {
            const letter = Array.findFirst(Struct.keys(LETTERS), (held) => LETTERS[held].contains(text.codePointAt(unit.start) ?? 0));
            const own = Option.exists(letter, (held) => letters[held]);
            const mapped = transform.pipe(
                Option.filter(() => own && (lowered || Option.contains(letter, 'lower'))),
                Option.map((cased) => cased.text.slice(cased.offset(unit.start), cased.offset(unit.end))),
                Option.filter((held) => held !== unit.slice(text)),
            );
            const piece = Option.getOrElse(mapped, () => unit.slice(text));
            const [, points] = Array.mapAccum(Array.fromIterable(piece), 0, (at, character) => [at + character.length, { point: character.codePointAt(0) ?? 0, cluster: unit.start + (piece.length === unit.length ? at : 0) }] as const);
            return {
                unit,
                owner,
                caps: native ? style.caps : Option.match(standIn, { onNone: () => 'normal' as const, onSome: ({ caps }) => (lowered && !own ? 'normal' : caps) }),
                scale: synthesized && own ? style.smallCapScale : 1,
                mapped: Option.isSome(mapped),
                points,
            };
        });
    });
    const segments = Array.match(units, {
        onEmpty: () => [{ span, script, caps: style.caps, scale: 1, points: [] }],
        onNonEmpty: (held) => {
            const groups = Array.groupWith(held, (next, head) => next.owner === head.owner && next.caps === head.caps && next.scale === head.scale);
            return groups.map((group) => ({
                ...Struct.pick(Array.headNonEmpty(group), ['caps', 'scale']),
                span: Span.hull(Array.map(group, Struct.get('unit'))),
                script: groups.length === 1 ? script : Option.some(Array.headNonEmpty(group).owner.code),
                points: group.some(Struct.get('mapped')) ? group.flatMap(Struct.get('points')) : [],
            }));
        },
    });
    const directed = vertical ? Option.some('TTB' as const) : Option.orElse(direction, () => Option.liftPredicate(BidiInfo.base(span.slice(text)), () => segments.length > 1));
    const precise = PRECISE(font);
    const laid = (styled: CharacterStyle, placement: { readonly scale: Point; readonly offset: Point }) => {
        const parts = segments.map((segment) => {
            const own = segment.caps === styled.caps ? styled : CharacterStyle.make({ ...styled, caps: segment.caps });
            const scale = Point.scale(placement.scale, segment.scale);
            BUFFER.reset();
            Array.match(segment.points, {
                onEmpty: () => BUFFER.addText(text, segment.span.start, segment.span.length),
                onNonEmpty: (points) => {
                    BUFFER.addText(text, segment.span.start, 0);
                    points.forEach(({ point, cluster }) => BUFFER.add(point, cluster));
                    BUFFER.addText(text, segment.span.end, 0);
                },
            });
            BUFFER.setClusterLevel(ClusterLevel[clusterLevel]);
            BUFFER.setFlags(Number.sumAll(flags.map((flag) => BufferFlag[flag])));
            Option.match(style.language, { onNone: Function.constVoid, onSome: (language) => BUFFER.setLanguage(language) });
            Option.match(segment.script, { onNone: Function.constVoid, onSome: (code) => BUFFER.setScript(code) });
            Option.match(directed, { onNone: Function.constVoid, onSome: (key) => BUFFER.setDirection(HarfBuzzDirection[key]) });
            BUFFER.guessSegmentProperties();
            const characters = BUFFER.getGlyphInfos();
            precise.font.setPtem(style.size * scale.y);
            shape(precise.font, BUFFER, [
                ...Record.collect(own.resolveFeatures(false), (tag, value) => new Feature(tag, value)),
                ...scripts.filter(({ spacing }) => spacing !== 'cursive').flatMap(({ span: { start, end } }) => Record.collect(own.resolveFeatures(true), (tag, value) => new Feature(tag, value, start, end))),
                ...features,
            ]);
            return {
                characters,
                glyphs: Array.zipWith(BUFFER.getGlyphInfos(), BUFFER.getGlyphPositions(), (info, at) => ({
                    glyph: info.codepoint,
                    cluster: info.cluster,
                    mask: info.flags,
                    placed: { xAdvance: precise.em(at.xAdvance) * scale.x, yAdvance: precise.em(at.yAdvance) * scale.y, xOffset: precise.em(at.xOffset) * scale.x + placement.offset.x, yOffset: precise.em(at.yOffset) * scale.y + placement.offset.y },
                    extents: Option.map(Option.fromUndefinedOr(precise.font.glyphExtents(info.codepoint)), (box) => ({ xBearing: precise.em(box.xBearing) * scale.x, yBearing: precise.em(box.yBearing) * scale.y, width: precise.em(box.width) * scale.x, height: precise.em(box.height) * scale.y })),
                    scale,
                })),
            };
        });
        return { characters: parts.flatMap(Struct.get('characters')), glyphs: (Option.contains(directed, 'RTL') ? parts.toReversed() : parts).flatMap(Struct.get('glyphs')) };
    };
    const featured = laid(style, { scale: Point.of(1, 1), offset: Point.zero });
    const shaped = { normal: Option.none(), sub: metrics.subscript, super: metrics.superscript }[style.position].pipe(
        Option.filter(() => style.synthesis.position === 'auto'),
        Option.match({
            onNone: () => featured,
            onSome: ({ size, offset }) => {
                const plain = laid(CharacterStyle.make({ ...style, position: 'normal' }), { scale: Point.of(size.x, size.y), offset: Point.of(offset.x, offset.y) });
                const ids = Record.map({ variant: featured, normal: plain }, ({ glyphs }) => Map.groupBy(glyphs, Struct.get('cluster')));
                const blank = new Set(featured.characters.filter(({ codepoint }) => BLANK.contains(codepoint) || IGNORABLE.contains(codepoint)).map(Struct.get('cluster')));
                const same = Array.makeEquivalence(Number.Equivalence);
                return ids.normal.keys().every((cluster) => blank.has(cluster) || !same((ids.variant.get(cluster) ?? []).map(Struct.get('glyph')), (ids.normal.get(cluster) ?? []).map(Struct.get('glyph')))) ? featured : plain;
            },
        }),
    );
    return { ...formatted, ...shaped, span, direction, scripts };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
