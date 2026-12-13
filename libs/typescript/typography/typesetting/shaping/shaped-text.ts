import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Equal, Function, Number, Option, Record, Schema, SchemaGetter, SchemaIssue, Struct, Tuple } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction as HarfBuzzDirection, Feature, type Font, GlyphClass, GlyphFlag, shape } from 'harfbuzzjs';
import { CodePointSetData, GeneralCategory } from 'icu';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';
import { initial } from '#/style/initial';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = CharacterStyle.make({});
const BUFFER = new Buffer();
const FORMAT = CodePointSetData.createGeneralCategoryGroup(GeneralCategory.Format.toGroup());
const IGNORABLE = CodePointSetData.createDefaultIgnorableCodePoint();
const BLANK = CodePointSetData.createWhiteSpace();
const LETTERS = {
    lower: { points: CodePointSetData.createChangesWhenUppercased(), folding: 'uppercase' },
    upper: { points: CodePointSetData.createChangesWhenLowercased(), folding: 'lowercase' },
} as const;
const CAPITALS = Record.map(
    {
        normal: { letters: [], fallback: [] },
        'small-caps': { letters: ['lower'], fallback: [] },
        'all-small-caps': { letters: ['lower', 'upper'], fallback: [] },
        'petite-caps': { letters: ['lower'], fallback: [{ caps: 'small-caps', folded: Option.none() }] },
        'all-petite-caps': { letters: ['lower', 'upper'], fallback: [{ caps: 'all-small-caps', folded: Option.none() }] },
        unicase: { letters: ['upper'], fallback: [{ caps: 'small-caps', folded: Option.some('upper') }] },
        'titling-caps': { letters: [], fallback: [] },
    } satisfies Record<CharacterStyle['caps'], { readonly letters: readonly (keyof typeof LETTERS)[]; readonly fallback: readonly { readonly caps: CharacterStyle['caps']; readonly folded: Option.Option<keyof typeof LETTERS> }[] }>,
    ({ letters, fallback }, caps) => ({ letters, candidates: [{ caps, folded: Option.none() }, ...fallback], tags: Record.keys(CharacterStyle.make({ caps }).resolveFeatures(false)) }),
);
const UNKERNED = Record.collect(CharacterStyle.make({ kerning: 'none' }).resolveFeatures(false), (tag, value) => new Feature(tag, value));
const PROGRESSION = { [-1]: Option.some('LTR' as const), 0: Option.none(), 1: Option.some('RTL' as const) };
const FLOW = { LTR: { order: 'LTR', advance: Point.of(1, 0) }, RTL: { order: 'RTL', advance: Point.of(1, 0) }, TTB: { order: 'LTR', advance: Point.of(0, -1) } } as const;
const SAME_GLYPHS = Array.makeEquivalence(Struct.makeEquivalence({ glyph: Number.Equivalence }));
const GLYPH_FLAG_NAMES = Struct.keys(Struct.omit(GlyphFlag, ['DEFINED']));
const GLYPH_CLASSES = Array.sortWith(Struct.keys(GlyphClass), (name) => GlyphClass[name], Number.Order);
const GLYPH_FLAGS_BY_MASK = Array.makeBy(GlyphFlag.DEFINED + 1, (mask) => GLYPH_FLAG_NAMES.filter((flag) => (mask & GlyphFlag[flag]) !== 0));
const PRECISE = Function.memoize((font: Font) => {
    const units = font.face.upem * Number.nextPow2(1 / Path.Tolerance.binary32(font.face.upem));
    const scaled = font.subFont();
    scaled.setScale(units, units);
    return { font: scaled, em: (value: number) => value / units };
});
const CLASSIFIED = Function.memoize((face: Font['face']) => Option.exists(Option.fromUndefinedOr(face.referenceTable('GDEF')), (table) => table.byteLength >= 6 && new DataView(table.buffer, table.byteOffset, table.byteLength).getUint16(4) !== 0));

// --- [MODELS] --------------------------------------------------------------------------

const FeatureString = Schema.String.check(Schema.isPattern(/^[\u{20}-\u{7E}]+$/u)).pipe(
    Schema.decodeTo(Schema.instanceOf(Feature), {
        decode: SchemaGetter.transformEffect((given, options) => Effect.fromOption(Option.fromUndefinedOr(Feature.fromString(given)), () => new SchemaIssue.InvalidValue({ expected: 'HarfBuzz feature string' }, given, options))),
        encode: SchemaGetter.String(),
    }),
);
const optional = <S extends Schema.Top>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));
class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        text: Schema.String,
        item: optional(Span),
        features: Schema.Array(FeatureString).pipe(initial(Effect.succeed([]))),
        kerns: Schema.Array(Schema.Struct({ index: Schema.Natural, length: Schema.Int.check(Schema.isGreaterThan(0)), kerning: Schema.Finite, stated: Schema.Finite.pipe(initial(Effect.succeed(0))), baselineShift: Schema.Finite })).pipe(initial(Effect.succeed([]))),
        script: optional(ScriptRun.fields.code),
        direction: CharacterStyle.fields.direction,
        vertical: Schema.Boolean.pipe(initial(Effect.succeed(false))),
        clusterLevel: Schema.Literals(Struct.keys(Struct.omit(ClusterLevel, ['DEFAULT']))).pipe(initial(Effect.succeed('MONOTONE_CHARACTERS'))),
        flags: Schema.UniqueArray(Schema.Literals(Struct.keys(Struct.omit(BufferFlag, ['DEFAULT', 'DEFINED'])))).pipe(initial(Effect.succeed([]))),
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
        const { text, span, kerns, directed, scripts, characters, glyphs } = position(face, run, style);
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
        const clusters = Map.groupBy(shaped, Struct.get('cluster'));
        const middle = ({ yOffset, extents }: (typeof shaped)[number]) => Option.map(extents, (box) => yOffset + box.yBearing + box.height / 2);
        const [, centers] = Array.mapAccum(style.marks.y === 0 ? [] : Array.sortWith(clusters, Tuple.get(0), Number.Order), Option.none<number>(), (current, [cluster, held]) => {
            const center = Option.match(
                Array.findFirst(held, (glyph) => glyph.class !== 'MARK'),
                { onNone: () => current, onSome: middle },
            );
            return [center, [cluster, center] as const] as const;
        });
        const bases = new Map(centers);
        const direction = directed.pipe(
            Option.orElse(() => PROGRESSION[Number.Order(glyphs.at(0)?.cluster ?? 0, glyphs.at(-1)?.cluster ?? 0)]),
            Option.getOrElse(() => BidiInfo.base(span.slice(text))),
        );
        const across = Point.scale(Point.perpendicular(FLOW[direction].advance), style.size);
        const shifts = new Map(kerns.flatMap(({ index, length, baselineShift }) => Array.makeBy(length, (step) => [index + step, Point.scale(across, baselineShift)] as const)));
        const moved = shaped.map((glyph) => {
            const { x, y } = glyph.class === 'MARK' ? style.marks : Point.zero;
            const below = Option.exists(bases.get(glyph.cluster) ?? Option.none(), (base) => Option.exists(middle(glyph), Number.isLessThan(base)));
            const shift = shifts.get(glyph.cluster) ?? Point.zero;
            return { ...glyph, xOffset: glyph.xOffset + x * style.size + shift.x, yOffset: glyph.yOffset + (below ? -y : y) * style.size + shift.y };
        });
        const separator = (unit: Span) => CharacterStyle.separators.has(text.codePointAt(unit.start) ?? 0);
        const tracking = scripts.flatMap(({ span: within, spacing }) => Span.graphemes(text, within).filter((unit) => Iterator.from(unit.slice(text)).some((character) => !FORMAT.contains(character.codePointAt(0) ?? 0)) && (spacing !== 'cursive' || separator(unit))));
        const words = style.wordSpacing === 0 ? [] : Span.graphemes(text, span).filter(separator);
        const [, missing] = Array.mapAccum(characters, Array.empty<(typeof shaped)[number]>(), (owner, { cluster, codepoint }) => {
            const own = clusters.get(cluster) ?? owner;
            return [own, own.some(({ glyph }) => glyph === 0) ? [String.fromCodePoint(codepoint)] : []] as const;
        });
        return ShapedText.make({
            text,
            span,
            size: style.size,
            direction,
            glyphs: spaced({ glyphs: moved, span, direction }, [
                ...kerns.map(({ index, kerning, stated }) => [index, (kerning - (span.contains(index) ? stated : 0)) * style.size] as const),
                ...tracking.map(({ end }) => [end, style.tracking * style.size] as const),
                ...words.map(({ end }) => [end, style.wordSpacing * style.size] as const),
            ]),
            missing: Array.dedupe(missing.flat()),
        });
    };
    static readonly measureKerning = (face: Pick<Face, 'font' | 'layout' | 'metrics'>, run: Run, style = UNSTYLED) => {
        const { kerned, unkerned } = Record.map({ kerned: run, unkerned: { ...run, features: [...run.features, ...UNKERNED] } }, (given) => position(face, given, style).glyphs);
        const edges = (span: Span) => {
            const within = ({ cluster }: (typeof kerned)[number]) => span.contains(cluster);
            return Option.all({ first: Array.findFirstIndex(kerned, within), last: Array.findLastIndex(kerned, within) });
        };
        return (preceding: Span, following: Span) =>
            Option.zipWith(edges(preceding), edges(following), (own, next) => {
                const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                return (positionShift(kerned, left, right) - positionShift(unkerned, left, right)) * style.size;
            }).pipe(Option.getOrElse(() => 0));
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
                Option.toArray(extents).flatMap(({ xBearing, yBearing, width, height }) => {
                    const x = pen.x + xOffset + xBearing;
                    const y = pen.y + yOffset + yBearing;
                    return width === 0 && height === 0 ? [] : [Point.of(x, y), Point.of(x + width, y + height)];
                }),
            ),
        );
    }
    space(rows: Parameters<typeof spaced>[1]) {
        return ShapedText.make({ ...this, glyphs: spaced(this, rows) });
    }
    unsafe(cluster: number) {
        const held = this.glyphs.filter((glyph) => glyph.cluster === cluster);
        return cluster > this.span.start && cluster < this.span.end && (Array.isReadonlyArrayEmpty(held) || held.some(({ flags }) => flags.includes('UNSAFE_TO_BREAK')));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const spaced = ({ glyphs, span, direction }: Pick<ShapedText, 'glyphs' | 'span' | 'direction'>, rows: Iterable<readonly [offset: number, amount: number]>) => {
    const { order, advance } = FLOW[direction];
    const indexed = glyphs.map(({ cluster }, at) => ({ cluster, at }));
    const trailing = new Map(Array.window([...Array.sortWith(Direction.reorder(order, indexed), Struct.get('cluster'), Number.Order), { cluster: span.end, at: -1 }], 2).flatMap(([own, next]) => (next.cluster > own.cluster ? [[next.cluster, own.at] as const] : [])));
    const added = Map.groupBy(rows, ([offset]) => trailing.get(offset));
    return glyphs.map((glyph, at) => {
        const { x, y } = Point.scale(advance, Math.sumPrecise((added.get(at) ?? []).map(Tuple.get(1))));
        return { ...glyph, xAdvance: glyph.xAdvance + x, yAdvance: glyph.yAdvance + y, xOffset: glyph.xOffset + Direction.toVisual(order, 0, x)[0] };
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
    const owners = style.tracking === 0 && style.caps === 'normal' ? [] : ScriptRun.of(text, span);
    const scripts = style.tracking === 0 ? [] : owners;
    const units = (style.caps === 'normal' ? [] : owners).flatMap((owner) => {
        const { letters, candidates } = CAPITALS[style.caps];
        const { caps, folded, scale } = Option.match(
            Array.findFirst(candidates, (candidate) => CAPITALS[candidate.caps].tags.every((tag) => layout.supports(tag, owner.code))),
            {
                onNone: () => ({ caps: 'normal' as const, ...{ auto: { folded: Option.some('lower' as const), scale: style.smallCapScale }, none: { folded: Option.none(), scale: 1 } }[style.synthesis.smallCaps] }),
                onSome: (candidate) => ({ ...candidate, scale: 1 }),
            },
        );
        const transform = Option.map(folded, (letter) => TextTransform.of(text, [{ span: owner.span, style: { transform: { ...UNSTYLED.transform, case: LETTERS[letter].folding }, language: style.language } }]));
        return Span.graphemes(text, owner.span).map((unit) => {
            const source = unit.slice(text);
            const letter = Array.findFirst(Struct.keys(LETTERS), (key) => LETTERS[key].points.contains(source.codePointAt(0) ?? 0));
            const own = Option.exists(letter, (key) => Array.contains(letters, key));
            const piece = transform.pipe(
                Option.filter(() => own && Equal.equals(letter, folded)),
                Option.match({ onNone: () => source, onSome: (cased) => cased.text.slice(cased.offset(unit.start), cased.offset(unit.end)) }),
            );
            return {
                unit,
                owner,
                caps: own || Option.isNone(folded) ? caps : ('normal' as const),
                scale: own ? scale : 1,
                piece,
                mapped: piece !== source,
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
                points: group.some(Struct.get('mapped')) ? group.flatMap(({ unit, piece }) => Array.mapAccum(piece, 0, (at, character) => [at + character.length, { point: character.codePointAt(0) ?? 0, cluster: unit.start + (piece.length === unit.length ? at : 0) }] as const)[1]) : [],
            }));
        },
    });
    const directed = Option.firstSomeOf([vertical ? Option.some('TTB' as const) : Option.none(), formatted.direction, style.direction, Option.map(Array.get(segments, 1), () => BidiInfo.base(span.slice(text)))]);
    const precise = PRECISE(font);
    const laid = (styled: CharacterStyle, { size, offset }: Option.Option.Value<Face['metrics']['subscript']>) => {
        const parts = segments.map((segment) => {
            const own = segment.caps === styled.caps ? styled : CharacterStyle.make({ ...styled, caps: segment.caps });
            const scale = Point.scale(size, segment.scale);
            const { x, y } = Record.map(scale, (factor) => (value: number) => precise.em(value) * factor);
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
            BUFFER.setLanguage(Option.getOrElse(style.language, () => ''));
            BUFFER.setScript(Option.getOrElse(segment.script, () => ''));
            BUFFER.setDirection(HarfBuzzDirection[Option.getOrElse(directed, () => 'INVALID' as const)]);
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
                    placed: { xAdvance: x(at.xAdvance), yAdvance: y(at.yAdvance), xOffset: x(at.xOffset) + offset.x, yOffset: y(at.yOffset) + offset.y },
                    extents: Option.map(Option.fromUndefinedOr(precise.font.glyphExtents(info.codepoint)), (box) => ({ xBearing: x(box.xBearing), yBearing: y(box.yBearing), width: x(box.width), height: y(box.height) })),
                    scale,
                })),
            };
        });
        return { characters: parts.flatMap(Struct.get('characters')), glyphs: Option.match(directed, { onNone: () => parts, onSome: (own) => Direction.reorder(FLOW[own].order, parts) }).flatMap(Struct.get('glyphs')) };
    };
    const featured = laid(style, { size: Point.of(1, 1), offset: Point.zero });
    const shaped = { normal: Option.none(), sub: metrics.subscript, super: metrics.superscript }[style.position].pipe(
        Option.filter(() => style.synthesis.position === 'auto'),
        Option.match({
            onNone: () => featured,
            onSome: (placement) => {
                const plain = laid(CharacterStyle.make({ ...style, position: 'normal' }), placement);
                const blank = new Set(featured.characters.filter(({ codepoint }) => BLANK.contains(codepoint) || IGNORABLE.contains(codepoint)).map(Struct.get('cluster')));
                const variants = Map.groupBy(featured.glyphs, Struct.get('cluster'));
                return Map.groupBy(plain.glyphs, Struct.get('cluster'))
                    .entries()
                    .every(([cluster, glyphs]) => blank.has(cluster) || !SAME_GLYPHS(variants.get(cluster) ?? [], glyphs))
                    ? featured
                    : plain;
            },
        }),
    );
    return { ...formatted, ...shaped, span, directed, scripts };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
