import { Script } from '@rasm/icu/icu4x';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, type Data, Function, Number, Option, Order, type Record, Struct } from 'effect';
import { Line } from '#/composition/line';
import type { FontMetrics } from '#/font/metrics';
import { ScriptRun } from '#/text/script-run';
import type { ShapedText } from '#/text/shaped-text';
import type { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const CJK = new Set([Script.Han, Script.Hiragana, Script.Katakana, Script.Bopomofo, Script.Hangul].map((script) => script.shortName()));

// --- [TYPES] ---------------------------------------------------------------------------

type Row = Record.ReadonlyRecord<'anchor' | 'stroke' | 'weight', number>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decoration = (
    line: Line,
    {
        kind,
        span,
        thickness,
        skipInk = 'auto',
    }: { readonly kind: Data.TaggedEnum<{ Underline: { readonly position?: 'from-font' | 'alphabetic' | 'under'; readonly offset?: number }; Overline: { readonly offset?: number }; LineThrough: { readonly offset?: number } }>; readonly span?: Span; readonly thickness?: number; readonly skipInk?: keyof typeof SKIPS },
) => {
    const { away, centering, stroke, edge, pool } = RULES[kind._tag === 'Underline' ? (kind.position ?? 'from-font') : kind._tag];
    const selected = span === undefined ? [{ start: -Infinity, end: Infinity }] : line.selection(span);
    const runs = line.placedRuns().flatMap(({ run, left, right }) => {
        const covered = selected.map(({ start, end }) => ({ start: Math.max(left, start), end: Math.min(right, end) })).filter(({ start, end }) => end > start);
        const described = (shaped: ShapedText) => {
            const { metrics } = shaped.font;
            return covered.map(({ start, end }) => ({ start, end, left, shaped, weight: end - start, anchor: edge(metrics) * shaped.size + away * (kind.offset ?? 0), stroke: metrics[stroke].thickness * shaped.size }));
        };
        return Line.Run.$is('Shaped')(run) ? described(run.shaped) : [];
    });
    const crossed = Region.of(Path.concat(...runs.filter(({ shaped }) => centering !== 0 && SKIPS[skipInk](shaped)).map(({ shaped, left }) => shaped.drawing.place(Point.of(left, 0)).outline()))).components();
    return runs.flatMap((run) => {
        const pooled = Array.prepend(
            runs.filter((other) => other !== run && (centering !== 0 || other.shaped.size === run.shaped.size)),
            run,
        );
        const width = thickness ?? weighted('stroke')(pooled);
        const position = pool(pooled) + (centering * width) / 2;
        const band = Box.fromBounds({ minX: run.start, maxX: run.end, minY: position - width / 2, maxY: position + width / 2 });
        const reach = band.pad(width, 0);
        const clip = Region.of(Path.fromShape({ _tag: 'Rect', ...Struct.pick(reach, ['x', 'y', 'width', 'height']) }));
        const cuts = Array.sortWith(
            crossed.filter((piece) => Option.exists(piece.bounds(), (bounds) => bounds.intersects(reach))).flatMap((piece) => Option.toArray(piece.combine(clip, 'intersection').bounds())),
            Struct.get('minX'),
            Order.Number,
        );
        const [last, segments] = Array.mapAccum(cuts, band.minX, (start, cut) => [Math.max(start, cut.maxX + width), { start, end: Math.min(cut.minX - width, band.maxX) }] as const);
        return [...segments, { start: last, end: band.maxX }].flatMap(({ start, end }) => (end > start ? [{ start, end, position, thickness: width }] : []));
    });
};

const SKIPS = { auto: ({ text, span }: ShapedText) => ScriptRun.of(text, span).some(({ code }) => !CJK.has(code)), all: Function.constTrue, none: Function.constFalse };

const weighted = (field: 'anchor' | 'stroke') => (rows: readonly Row[]) => Math.sumPrecise(rows.map((row) => row[field] * row.weight)) / Math.sumPrecise(rows.map(Struct.get('weight')));

const RULES = {
    'from-font': { away: -1, centering: -1, stroke: 'underline', edge: ({ underline }) => underline.position + underline.thickness / 2, pool: weighted('anchor') },
    alphabetic: { away: -1, centering: -1, stroke: 'underline', edge: () => 0, pool: weighted('anchor') },
    under: { away: -1, centering: -1, stroke: 'underline', edge: ({ horizontal }) => horizontal.descender, pool: (rows) => Number.ReducerMin.combineAll(rows.map(Struct.get('anchor'))) },
    Overline: { away: 1, centering: 1, stroke: 'underline', edge: ({ horizontal }) => horizontal.ascender, pool: (rows) => Number.ReducerMax.combineAll(rows.map(Struct.get('anchor'))) },
    LineThrough: { away: 1, centering: 0, stroke: 'strikeout', edge: ({ strikeout }) => strikeout.position, pool: weighted('anchor') },
} as const satisfies Record<string, { readonly away: number; readonly centering: number; readonly stroke: 'underline' | 'strikeout'; readonly edge: (metrics: FontMetrics) => number; readonly pool: (rows: readonly Row[]) => number }>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { decoration };
