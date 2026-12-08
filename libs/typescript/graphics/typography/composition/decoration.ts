import { Region } from '@rasm/vector/painting/region';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Data, Function, Option, Order, Struct } from 'effect';
import { Script } from 'icu';
import { Caret } from '#/composition/caret';
import { Line } from '#/composition/line';
import type { Paragraph } from '#/composition/paragraph';
import type { Metrics } from '#/font/metrics';
import { Outline } from '#/shaping/outline';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { ScriptRun } from '#/text/script';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = Data.TaggedEnum<{
    Underline: { readonly position: keyof typeof UNDERLINES; readonly offset: number };
    Overline: { readonly offset: number };
    LineThrough: { readonly offset: number };
}>;
type Row = { readonly anchor: number; readonly stroke: number; readonly weight: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARK = 0.5;
const UNMARKED = /^[\p{Z}\p{P}\p{Cc}\p{Cf}\p{Cn}]$/u;
const SYMBOLS = new Set('#%‰‱٪؉؊&⁊@§¶⁋⁓〽');
const CJK = new Set([Script.Han, Script.Hiragana, Script.Katakana, Script.Bopomofo, Script.Hangul].map((script) => script.shortName()));
const INKED = {
    auto: (shaped: ShapedText) => ScriptRun.of(shaped.text, shaped.span).some(({ code }) => !CJK.has(code)),
    all: Function.constTrue,
    none: Function.constFalse,
} as const satisfies Record<string, (shaped: ShapedText) => boolean>;
const PLACEMENTS = {
    over: (metrics) => Math.min(metrics.extents.horizontal.ascender, metrics.emBox().ascender) - metrics.emBox().descender * MARK,
    under: (metrics) => Math.max(metrics.extents.horizontal.descender, metrics.emBox().descender) - metrics.emBox().ascender * MARK,
} as const satisfies Record<string, (metrics: Metrics) => number>;

// --- [MODELS] --------------------------------------------------------------------------

const Kind = Data.taggedEnum<Kind>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const shapedRuns = (line: Line) => line.placed().flatMap(({ run, left, right }) => Line.Run.match(run, { Shaped: (shaped) => [{ ...shaped, left, right }], Inline: () => [] }));
const weighted = (value: (row: Row) => number) => (rows: readonly Row[]) => Math.sumPrecise(rows.map((row) => value(row) * row.weight)) / Math.sumPrecise(rows.map(Struct.get('weight')));
const UNDERLINES = {
    'from-font': { edge: ({ underline }) => underline.position + underline.thickness / 2, pool: weighted(Struct.get('anchor')) },
    alphabetic: { edge: Function.constant(0), pool: weighted(Struct.get('anchor')) },
    under: { edge: ({ extents }) => extents.horizontal.descender, pool: (rows) => Array.min(Array.map(rows, Struct.get('anchor')), Order.Number) },
} as const satisfies Record<string, { readonly edge: (metrics: Metrics) => number; readonly pool: (rows: Array.NonEmptyReadonlyArray<Row>) => number }>;
const rules = Kind.$match({
    Underline: ({ position, offset }) => ({ sign: -1, skips: true, stroke: ({ underline }: Metrics) => underline, ...UNDERLINES[position], offset: -offset, group: Function.constant(0) }),
    Overline: ({ offset }) => ({ sign: 1, skips: true, stroke: ({ underline }: Metrics) => underline, edge: ({ extents }: Metrics) => extents.horizontal.ascender, pool: (rows: Array.NonEmptyReadonlyArray<Row>) => Array.max(Array.map(rows, Struct.get('anchor')), Order.Number), offset, group: Function.constant(0) }),
    LineThrough: ({ offset }) => ({ sign: 0, skips: false, stroke: ({ strikeout }: Metrics) => strikeout, edge: ({ strikeout }: Metrics) => strikeout.position, pool: weighted(Struct.get('anchor')), offset, group: Function.identity<number> }),
});
const Decoration = {
    Kind,
    of: (line: Line, { kind, thickness, skipInk }: { readonly kind: Kind; readonly thickness: Option.Option<number>; readonly skipInk: keyof typeof INKED }) => {
        const rule = rules(kind);
        const runs = shapedRuns(line)
            .filter(({ left, right }) => right > left)
            .map((run) => {
                const metrics = run.face.metrics.at(run.font);
                return { ...run, weight: run.right - run.left, anchor: rule.edge(metrics) * run.shaped.size + rule.offset, stroke: rule.stroke(metrics).thickness * run.shaped.size };
            });
        const ink = Region.of(Path.concat(...runs.filter(({ shaped }) => rule.skips && INKED[skipInk](shaped)).map(({ shaped, font, left }) => Outline.text(shaped.placed(Point.zero), shaped.size, { font }).map((point) => Point.add(point, Point.of(left, 0)))))).components();
        return runs.flatMap((run) => {
            const pooled = Array.prepend(
                runs.filter((other) => other !== run && rule.group(other.shaped.size) === rule.group(run.shaped.size)),
                run,
            );
            const width = Option.getOrElse(thickness, () => weighted(Struct.get('stroke'))(pooled));
            const position = rule.pool(pooled) + (rule.sign * width) / 2;
            const band = Box.fromBounds({ minX: run.left, maxX: run.right, minY: position - width / 2, maxY: position + width / 2 });
            const reach = band.pad(width, 0);
            const clip = Region.of(Path.fromShape({ _tag: 'Rect', ...Struct.pick(reach, Struct.keys(Box.fields)) }));
            const cuts = Array.sortWith(
                ink.filter((piece) => Option.exists(piece.bounds(), (bounds) => bounds.intersects(reach))).flatMap((piece) => Option.toArray(piece.combine(clip, 'intersection').bounds())),
                Struct.get('minX'),
                Order.Number,
            );
            const [last, drawn] = Array.mapAccum(cuts, band.minX, (start, cut) => [Math.max(start, cut.maxX + width), { start, end: Math.min(cut.minX - width, band.maxX) }] as const);
            return [...drawn, { start: last, end: band.maxX }].filter(({ start, end }) => end > start).map((segment) => ({ ...segment, position, thickness: width }));
        });
    },
    emphasis: (paragraph: Pick<Paragraph, 'source' | 'text' | 'offset'>, line: Line, { mark, position }: { readonly mark: string; readonly position: keyof typeof PLACEMENTS }) => {
        const graphemes = Array.window(Caret.of(paragraph, line).positions, 2).filter(([before, after]) => before.offset < after.offset && Iterator.from(paragraph.source.slice(before.offset, after.offset)).some((character) => !UNMARKED.test(character) || SYMBOLS.has(character.normalize('NFKD'))));
        return shapedRuns(line).flatMap(({ shaped, face, font, span }) => {
            const metrics = face.metrics.at(font);
            const drawn = ShapedText.of({ font, layout: face.layout, metrics }, ShapedText.Run.make({ text: mark }), CharacterStyle.make({ size: shaped.size * MARK, features: { ruby: 1 } }));
            const shift = Point.of(-drawn.advance() / 2, PLACEMENTS[position](metrics) * shaped.size);
            const centered = ShapedText.make({ ...drawn, glyphs: drawn.glyphs.map((glyph) => ({ ...glyph, xOffset: glyph.xOffset + shift.x, yOffset: glyph.yOffset + shift.y })) });
            return graphemes.filter(([before]) => span.contains(before.offset)).map(([before, after]) => ({ x: (before.x + after.x) / 2, mark: centered }));
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Decoration };
