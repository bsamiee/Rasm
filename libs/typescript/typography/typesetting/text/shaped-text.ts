import { Buffer, BufferFlag, ClusterLevel, Direction } from '@rasm/harfbuzz/buffer';
import { Feature } from '@rasm/harfbuzz/feature';
import { shape } from '@rasm/harfbuzz/shape';
import { type GlyphClass, GlyphFlag } from '@rasm/harfbuzz/types';
import { CodePointSetData, GeneralCategory } from '@rasm/icu/icu4x';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Data, Function, Number, Option, Predicate, Record, Struct, Tuple, UndefinedOr } from 'effect';
import { Drawing } from '#/drawing';
import { TypesettingError } from '#/errors';
import type { FontInstance } from '#/font/instance';
import { CharacterStyle } from '#/style/character';
import { VARIANTS } from '#/style/variants';
import { BidiLevels } from '#/text/bidi-levels';
import type { TextDirection } from '#/text/direction';
import { ScriptRun } from '#/text/script-run';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';

// --- [VALUES] --------------------------------------------------------------------------

const BLANK = CodePointSetData.createWhiteSpace();
const BUFFER = new Buffer();
const FLAG_NAMES = Struct.keys(Struct.omit(GlyphFlag, ['DEFINED']));
const FLAGS = Array.makeBy(GlyphFlag.DEFINED + 1, (mask) => FLAG_NAMES.filter((flag) => (mask & GlyphFlag[flag]) !== 0));
const IGNORABLE = CodePointSetData.createDefaultIgnorableCodePoint();
const INVISIBLE = /^\p{Cf}+$/v;
const LETTERS = { lower: { points: CodePointSetData.createChangesWhenUppercased(), folding: 'uppercase' }, upper: { points: CodePointSetData.createChangesWhenLowercased(), folding: 'lowercase' } } as const;
const UNPLACED = { size: Point.of(1, 1), offset: Point.zero };

const CAPITALS = {
    normal: { letters: [], fallback: [] },
    'small-caps': { letters: ['lower'], fallback: [] },
    'all-small-caps': { letters: ['lower', 'upper'], fallback: [] },
    'petite-caps': { letters: ['lower'], fallback: [{ caps: 'small-caps' }] },
    'all-petite-caps': { letters: ['lower', 'upper'], fallback: [{ caps: 'all-small-caps' }] },
    unicase: { letters: ['upper'], fallback: [{ caps: 'small-caps', foldedCase: 'upper' }] },
    'titling-caps': { letters: [], fallback: [] },
} as const satisfies Record<CharacterStyle['caps'], { readonly letters: readonly Letter[]; readonly fallback: readonly { readonly caps: CharacterStyle['caps']; readonly foldedCase?: Letter }[] }>;

// --- [TYPES] ---------------------------------------------------------------------------

type Glyph = Record.ReadonlyRecord<'glyph' | 'cluster' | 'xAdvance' | 'yAdvance' | 'xOffset' | 'yOffset', number> & { readonly scale: Point; readonly class: keyof typeof GlyphClass; readonly flags: readonly (typeof FLAG_NAMES)[number][] };
type Letter = keyof typeof LETTERS;

type Setting = {
    readonly features: readonly { readonly tag: string; readonly value: number; readonly start?: number; readonly end?: number }[];
    readonly kerns: readonly { readonly index: number; readonly length: number; readonly kerning: number; readonly metricsKerning?: number; readonly baselineShift?: number }[];
    readonly vertical: boolean;
    readonly clusterLevel: Exclude<keyof typeof ClusterLevel, 'DEFAULT'>;
    readonly flags: readonly Exclude<keyof typeof BufferFlag, 'DEFAULT' | 'DEFINED'>[];
};

type Options = Partial<Omit<Setting, 'features'> & { readonly features: readonly (string | Setting['features'][number])[]; readonly span: Span; readonly script: string; readonly direction: TextDirection }>;

class ShapedText extends Data.Class<Setting & { readonly font: FontInstance; readonly text: string; readonly span: Span; readonly script: string; readonly direction: TextDirection; readonly glyphs: readonly Glyph[] }> {
    static readonly of = (instance: FontInstance, source: string, options: Options): ShapedText => {
        const { font, text, span, script = '', direction, features, kerns = [], vertical = false, clusterLevel = 'MONOTONE_CHARACTERS', flags = [] } = transformed(instance, source, options);
        const style = font.character;
        const setting = { font, text, span, script, features, kerns, vertical, clusterLevel, flags, direction: direction ?? Option.getOrElse(style.direction, () => BidiLevels.of(span.slice(text)).base()) };
        const scripts = style.tracking === 0 && style.caps === 'normal' ? [] : ScriptRun.of(text, span);
        const tracked = style.tracking === 0 ? [] : scripts;
        const spread = tracked.filter(({ spacing }) => spacing !== 'cursive').map(Struct.get('span'));
        const segments = style.caps === 'normal' ? [{ span, script, style, scale: 1, points: [] }] : capitals(setting, scripts);
        const glyphs = shifted(setting, position(setting, segments, spread));
        const separated = (unit: Span) => CharacterStyle.separators.has(text.codePointAt(unit.start) ?? 0);
        const trackedUnits = tracked.flatMap(({ span: scriptSpan, spacing }) => Span.graphemes(text, scriptSpan).filter((unit) => !INVISIBLE.test(unit.slice(text)) && (spacing !== 'cursive' || separated(unit))));
        const words = style.wordSpacing === 0 ? [] : Span.graphemes(text, span).filter(separated);
        return new ShapedText({ ...setting, glyphs }).space([
            ...kerns.map(({ index, kerning, metricsKerning = 0 }) => [index, (kerning - (span.contains(index) ? metricsKerning : 0)) * style.size] as const),
            ...trackedUnits.map(({ end }) => [end, style.tracking * style.size] as const),
            ...words.map(({ end }) => [end, style.wordSpacing * style.size] as const),
        ]);
    };

    get size() {
        return this.font.character.size;
    }

    get drawing() {
        const { font, size, span, text } = this;
        return new Drawing({ items: [Drawing.Item.Glyphs({ font, text: span.slice(text), glyphs: this.placedGlyphs().map(({ glyph, cluster, pen, xOffset, yOffset, scale }) => ({ glyph, cluster: cluster - span.start, x: pen.x + xOffset, y: pen.y + yOffset, scale: Point.scale(scale, size) })) })] });
    }

    clusters() {
        return CLUSTERS(this).all;
    }

    isUnsafeToBreak(offset: number) {
        const cluster = CLUSTERS(this).located.at(offset);
        return this.span.start < offset && offset < this.span.end && !Option.exists(cluster, ({ span, glyphs }) => span.start === offset && !glyphs.some((glyph) => glyph.flags.includes('UNSAFE_TO_BREAK')));
    }

    slice(span: Span): ShapedText {
        const indices = CLUSTERS(this).located.overlapping(span).flatMap(Struct.get('indices'));
        return this.isUnsafeToBreak(span.start) || this.isUnsafeToBreak(span.end)
            ? this.reshape({ span })
            : new ShapedText({ ...this, span, kerns: this.kerns.filter(({ index }) => span.contains(index - 1)), glyphs: indices.length === 0 ? [] : this.glyphs.slice(Number.ReducerMin.combineAll(indices), Number.ReducerMax.combineAll(indices) + 1) });
    }

    reshape(change: Options & { readonly text?: string; readonly font?: FontInstance }): ShapedText {
        const { font, text, glyphs: _, ...options } = { ...this, ...change };
        return ShapedText.of(font, text, { ...options, kerns: options.kerns.filter(({ index }) => options.span.contains(index - 1)) });
    }

    missing(): readonly string[] {
        return Array.dedupe(this.clusters().flatMap(({ span, glyphs }) => (glyphs.some(({ glyph }) => glyph === 0) ? Array.fromIterable(span.slice(this.text)) : [])));
    }

    advance() {
        return Math.sumPrecise(this.glyphs.map(({ xAdvance, yAdvance }) => xAdvance - yAdvance));
    }

    placedGlyphs(origin: Point = Point.zero) {
        return Array.mapAccum(this.glyphs, origin, (pen, glyph) => [Point.of(pen.x + glyph.xAdvance, pen.y + glyph.yAdvance), { ...glyph, pen }] as const)[1];
    }

    extents() {
        return Box.fromPoints(
            this.placedGlyphs().flatMap(({ glyph, pen, xOffset, yOffset, scale }) =>
                Option.toArray(this.font.extents(glyph)).flatMap(({ xBearing, yBearing, width, height }) => {
                    const toPoint = (x: number, y: number) => Point.of(pen.x + xOffset + x * scale.x * this.size, pen.y + yOffset + y * scale.y * this.size);
                    return width === 0 && height === 0 ? [] : [toPoint(xBearing, yBearing), toPoint(xBearing + width, yBearing + height)];
                }),
            ),
        );
    }

    space(rows: readonly (readonly [offset: number, amount: number])[]): ShapedText {
        const trailing = new Map((rows.length === 0 ? [] : this.clusters()).map(({ span, indices }) => [span.end, Array.lastNonEmpty(indices)] as const));
        const added = Map.groupBy(rows, ([offset]) => trailing.get(offset));
        const widened = (glyph: Glyph, amount: number): Glyph => (this.vertical ? { ...glyph, yAdvance: glyph.yAdvance - amount } : { ...glyph, xAdvance: glyph.xAdvance + amount, xOffset: glyph.xOffset + { LTR: 0, RTL: amount }[this.direction] });
        return rows.length === 0 ? this : new ShapedText({ ...this, glyphs: this.glyphs.map((glyph, index) => UndefinedOr.match(added.get(index), { onUndefined: () => glyph, onDefined: (amounts) => widened(glyph, Math.sumPrecise(amounts.map(Tuple.get(1)))) })) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const CLUSTERS = Function.memoize(({ glyphs, span, direction, vertical }: ShapedText) => {
    const indexed = glyphs.map((glyph, index) => ({ glyph, index, cluster: glyph.cluster }));
    const groups = Array.match(Array.sortWith(direction === 'RTL' && !vertical ? indexed.toReversed() : indexed, Struct.get('cluster'), Number.Order), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.cluster === right.cluster) });
    const all = groups.map((group, index) => ({ span: Span.between(Array.headNonEmpty(group).cluster, groups[index + 1]?.[0].cluster ?? span.end), glyphs: Array.map(group, Struct.get('glyph')), indices: Array.map(group, Struct.get('index')) }));
    return { all, located: Span.locate(all) };
});

const FEATURES = Record.map({ plain: false, tracked: true }, (isTracked) => Function.memoize((style: CharacterStyle) => Record.collect(style.resolveFeatures(isTracked), (tag, value) => new Feature(tag, value))));
const PLAIN = Function.memoize((style: CharacterStyle) => CharacterStyle.make({ ...style, position: 'normal' }));

const transformed = (font: FontInstance, text: string, options: Options): Omit<Options, 'features'> & Pick<Setting, 'features'> & { readonly font: FontInstance; readonly text: string; readonly span: Span } => {
    const { character } = font;
    const { transform, numberingSystem } = character;
    const { span = Span.of(text), kerns = [] } = options;
    const features = (options.features ?? []).map((setting) => (Predicate.isString(setting) ? Option.getOrThrowWith(Option.fromUndefinedOr(Feature.fromString(setting)), () => TypesettingError.of({ _tag: 'Unsupported' }, `OpenType feature ${setting}`)) : setting));
    const mapped = () => {
        const { text: set, offset } = TextTransform.of(text, [{ span: Span.of(text), style: character }]);
        return {
            ...options,
            font: font.restyle(CharacterStyle.make({ ...character, transform: CharacterStyle.of().transform, numberingSystem: Option.none() })),
            text: set,
            span: Span.between(offset(span.start), offset(span.end)),
            features: features.map(({ start = 0, end = text.length, ...setting }) => ({ ...setting, start: offset(start), end: offset(end) })),
            kerns: kerns.map(({ index, length, ...row }) => ({ ...row, index: offset(index), length: offset(index + length) - offset(index) })),
        };
    };
    return transform.case === 'none' && !transform.fullWidth && !transform.fullSizeKana && Option.isNone(numberingSystem) ? { ...options, font, text, span, features } : mapped();
};

const capitals = ({ text, font: { face, character: style }, script }: Pick<ShapedText, 'text' | 'font' | 'script'>, scripts: readonly ScriptRun[]) => {
    const { letters, fallback } = CAPITALS[style.caps];
    const units = scripts.flatMap((owner) => {
        const supported = [{ caps: style.caps }, ...fallback].find(({ caps }) => Struct.keys(VARIANTS.keywords.caps[caps]).every((tag) => face.layout.supports(tag, owner.code)));
        const synthesized = { auto: { caps: 'normal' as const, foldedCase: 'lower' as const, scale: style.smallCapScale }, none: { caps: 'normal' as const, scale: 1 } }[style.synthesis.smallCaps];
        const { caps, foldedCase, scale }: { readonly caps: CharacterStyle['caps']; readonly foldedCase?: Letter; readonly scale: number } = supported === undefined ? synthesized : { ...supported, scale: 1 };
        const caseMapping = foldedCase === undefined ? undefined : TextTransform.of(text, [{ span: owner.span, style: { transform: { ...CharacterStyle.of().transform, case: LETTERS[foldedCase].folding }, language: style.language } }]);
        return Span.graphemes(text, owner.span).map((unit) => {
            const source = unit.slice(text);
            const letter = letters.find((key) => LETTERS[key].points.contains(source.codePointAt(0) ?? 0));
            const piece = letter !== undefined && letter === foldedCase ? (caseMapping?.text.slice(caseMapping.offset(unit.start), caseMapping.offset(unit.end)) ?? source) : source;
            return { unit, owner, piece, mapped: piece !== source, caps: letter !== undefined || foldedCase === undefined ? caps : ('normal' as const), scale: letter === undefined ? 1 : scale };
        });
    });
    const groups = Array.match(units, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((next, head) => next.owner === head.owner && next.caps === head.caps && next.scale === head.scale) });
    return groups.map((group) => {
        const { caps, scale, owner } = Array.headNonEmpty(group);
        return {
            span: Span.hull(Array.map(group, Struct.get('unit'))),
            script: groups.length === 1 ? script : owner.code,
            style: caps === style.caps ? style : CharacterStyle.make({ ...style, caps }),
            scale,
            points: group.some(Struct.get('mapped')) ? group.flatMap(({ unit, piece }) => Array.mapAccum(piece, 0, (offset, character) => [offset + character.length, { point: character.codePointAt(0) ?? 0, cluster: unit.start + (piece.length === unit.length ? offset : 0) }] as const)[1]) : [],
        };
    });
};

const position = (
    setting: Omit<ConstructorParameters<typeof ShapedText>[0], 'glyphs'>,
    segments: readonly { readonly span: Span; readonly script: string; readonly style: CharacterStyle; readonly scale: number; readonly points: readonly { readonly point: number; readonly cluster: number }[] }[],
    spread: readonly Span[],
): readonly Glyph[] => {
    const { font, text, span, direction, vertical, features, clusterLevel, flags } = setting;
    const { face, character: style, metrics } = font;
    const holding = (test: (codePoint: number) => boolean) => new Set(Array.mapAccum(span.slice(text), span.start, (offset, character) => [offset + character.length, test(character.codePointAt(0) ?? 0) ? [offset] : []])[1].flat());
    const classified = face.handle.hasGlyphClasses();
    const marks = classified ? new Set<number>() : holding((point) => GeneralCategory.forChar(point) === GeneralCategory.NonspacingMark && !IGNORABLE.contains(point));
    const unclassified = (cluster: number) => (marks.has(cluster) ? 'MARK' : 'BASE_GLYPH');
    const bufferFlags = Number.sumAll(Array.dedupe(flags).map((flag) => BufferFlag[flag]));
    const overrides = features.map(({ tag, value, start, end }) => new Feature(tag, value, start, end));
    const lay = (styled: (segment: CharacterStyle) => CharacterStyle, { size, offset }: Option.Option.Value<FontInstance['metrics']['subscript']>) => {
        const parts = segments.map((segment) => {
            const scale = Point.scale(size, segment.scale);
            const resolved = styled(segment.style);
            BUFFER.reset();
            BUFFER.addText(text, segment.span.start, segment.points.length === 0 ? segment.span.length : 0);
            segment.points.forEach(({ point, cluster }) => BUFFER.add(point, cluster));
            Array.match(segment.points, { onEmpty: Function.constVoid, onNonEmpty: () => BUFFER.addText(text, segment.span.end, 0) });
            BUFFER.setClusterLevel(ClusterLevel[clusterLevel]);
            BUFFER.setFlags(bufferFlags);
            BUFFER.setLanguage(Option.getOrElse(style.language, () => ''));
            BUFFER.setScript(segment.script);
            BUFFER.setDirection(vertical ? Direction.TTB : Direction[direction]);
            BUFFER.guessSegmentProperties();
            font.font.setPtem(style.size * scale.y);
            shape(font.font, BUFFER, [...FEATURES.plain(resolved), ...spread.flatMap(({ start, end }) => FEATURES.tracked(resolved).map(({ tag, value }) => new Feature(tag, value, start, end))), ...overrides]);
            const positions = BUFFER.getGlyphPositions();
            return BUFFER.getGlyphInfos().map(({ codepoint, cluster, flags: mask }, index): Glyph => {
                const { xAdvance, yAdvance, xOffset, yOffset } = Array.getUnsafe(positions, index);
                const x = (units: number) => font.fromPosition(units) * scale.x;
                const y = (units: number) => font.fromPosition(units) * scale.y;
                return {
                    glyph: codepoint,
                    cluster,
                    xAdvance: x(xAdvance) * style.size,
                    yAdvance: y(yAdvance) * style.size,
                    xOffset: (x(xOffset) + offset.x) * style.size,
                    yOffset: (y(yOffset) + offset.y) * style.size,
                    scale,
                    class: classified ? font.glyphClass(codepoint) : unclassified(cluster),
                    flags: Array.getUnsafe(FLAGS, mask & GlyphFlag.DEFINED),
                };
            });
        });
        return (direction === 'RTL' && !vertical ? parts.toReversed() : parts).flat();
    };
    const featured = lay(Function.identity, UNPLACED);
    const placement = style.synthesis.position === 'auto' ? { normal: Option.none(), sub: metrics.subscript, super: metrics.superscript }[style.position] : Option.none();
    return Option.match(placement, {
        onNone: () => featured,
        onSome: (scriptPlacement) => {
            const plain = lay(PLAIN, scriptPlacement);
            const blank = holding((point) => BLANK.contains(point) || IGNORABLE.contains(point));
            const variants = Map.groupBy(featured, Struct.get('cluster'));
            const same = Array.makeEquivalence<Glyph>((left, right) => left.glyph === right.glyph);
            return Map.groupBy(plain, Struct.get('cluster'))
                .entries()
                .every(([cluster, glyphs]) => blank.has(cluster) || !same(variants.get(cluster) ?? [], glyphs))
                ? featured
                : plain;
        },
    });
};

const shifted = ({ font, kerns, vertical }: Pick<ShapedText, 'font' | 'kerns' | 'vertical'>, glyphs: readonly Glyph[]): readonly Glyph[] => {
    const { marks, size } = font.character;
    const rises = new Map(kerns.flatMap(({ index, length, baselineShift = 0 }) => (baselineShift === 0 ? [] : Array.makeBy(length, (step) => [index + step, baselineShift * size] as const))));
    const middle = ({ glyph, yOffset, scale }: Glyph) => Option.map(font.extents(glyph), ({ yBearing, height }) => yOffset + (yBearing + height / 2) * scale.y * size);
    const [, centers] = Array.mapAccum(marks.y === 0 ? [] : Array.sortWith(Map.groupBy(glyphs, Struct.get('cluster')), Tuple.get(0), Number.Order), Option.none<number>(), (current, [cluster, clusterGlyphs]) => {
        const center = Option.match(
            Array.findFirst(clusterGlyphs, (glyph) => glyph.class !== 'MARK'),
            { onNone: () => current, onSome: middle },
        );
        return [center, [cluster, center] as const] as const;
    });
    const bases = new Map(centers);
    return marks.x === 0 && marks.y === 0 && rises.size === 0
        ? glyphs
        : glyphs.map((glyph) => {
              const { x, y } = glyph.class === 'MARK' ? marks : Point.zero;
              const below = Option.exists(bases.get(glyph.cluster) ?? Option.none(), (base) => Option.exists(middle(glyph), Number.isLessThan(base)));
              const rise = rises.get(glyph.cluster) ?? 0;
              return { ...glyph, xOffset: glyph.xOffset + x * size + (vertical ? rise : 0), yOffset: glyph.yOffset + (below ? -y : y) * size + (vertical ? 0 : rise) };
          });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
