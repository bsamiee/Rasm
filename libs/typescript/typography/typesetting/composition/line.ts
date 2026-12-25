import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Data, Function, Number, Option, Order, type Record, Struct } from 'effect';
import type { Justification } from '#/composition/justification';
import type { FontMetrics } from '#/font/metrics';
import { CharacterStyle } from '#/style/character';
import type { ParagraphStyle } from '#/style/paragraph';
import { BidiLevels } from '#/text/bidi-levels';
import { TextDirection } from '#/text/direction';
import { ShapedText } from '#/text/shaped-text';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const MARK = 0.5;
const UNMARKED = /^[\p{Cc}\p{Cf}\p{Cn}\p{P}\p{Z}]$/v;
const SYMBOLS = new Set('#%‰‱٪؉؊&⁊@§¶⁋⁓〽');
const MARKS = { over: (metrics: FontMetrics) => metrics.content().ascender - metrics.emBox().descender * MARK, under: (metrics: FontMetrics) => metrics.content().descender - metrics.emBox().ascender * MARK };

// --- [TYPES] ---------------------------------------------------------------------------

type Sides = Record.ReadonlyRecord<'start' | 'end', number>;
type Place = { readonly level: number; readonly source: number; readonly span: Span };
type Run = Data.TaggedEnum<{
    Shaped: Place & { readonly shaped: ShapedText; readonly ratios: Record.ReadonlyRecord<keyof ParagraphStyle['spacing'], number> };
    Inline: Place & { readonly box: Record.ReadonlyRecord<'width' | 'ascent' | 'descent', number> & { readonly overhang?: Sides; readonly outline?: Path; readonly runs?: readonly { readonly run: Run; readonly x: number; readonly y: number }[] } };
}>;
type Caret = Record.ReadonlyRecord<'offset' | 'x' | 'level', number>;

const Run = Data.taggedEnum<Run>();

class Line extends Data.Class<
    Record.ReadonlyRecord<'offset' | 'slack' | 'ascent' | 'descent' | 'overflow', number> & {
        readonly paragraph: { readonly source: string; readonly text: string; readonly offset: (at: number) => number };
        readonly runs: Array.NonEmptyReadonlyArray<Run>;
        readonly direction: TextDirection;
        readonly ratio: Option.Option<number>;
        readonly hyphenated: boolean;
        readonly overfull: boolean;
        readonly addedWidths: (typeof Justification)['unadded'];
        readonly hang: Sides;
    }
> {
    static readonly Run = Run;
    static readonly tallest = Struct.makeReducer({ ascent: Number.ReducerMax, descent: Number.ReducerMax });
    static readonly advance = Run.$match({ Shaped: ({ shaped }) => Math.max(0, shaped.advance()), Inline: ({ box }) => box.width });
    static readonly outline = (run: Run, origin: Point) => Run.$match(run, { Shaped: ({ shaped }) => shaped.outline(origin), Inline: ({ box }) => box.outline?.map((point) => Point.add(point, origin)) ?? Path.empty });

    get span() {
        return Span.hull(Array.map(this.runs, Struct.get('span')));
    }
    advance() {
        return Math.sumPrecise(this.runs.map(Line.advance));
    }
    placed() {
        const order = BidiLevels.reorder(this.runs);
        const visual = Array.map(this.runs, (_, at) => Array.getUnsafe(order, at));
        return Array.mapAccum(visual, this.offset, (left, run) => {
            const right = left + Line.advance(run);
            return [right, { run, left, right, glyphs: Run.$is('Shaped')(run) ? run.shaped.placed(Point.of(left, 0)) : [] }] as const;
        })[1];
    }
    extents() {
        return Box.unionAll(
            this.placed()
                .flatMap(({ run, left, right }) => Run.$match(run, { Shaped: ({ shaped }) => Option.toArray(shaped.extents()).map((box) => Box.make({ ...box, x: box.x + left })), Inline: ({ box: { ascent, descent } }) => [Box.fromBounds({ minX: left, maxX: right, minY: -descent, maxY: ascent })] }))
                .filter((box) => !box.isEmpty),
        );
    }
    outline(origin: Point = Point.zero) {
        return Path.concat(...this.placed().map(({ run, left }) => Line.outline(run, Point.of(origin.x + left, origin.y))));
    }

    carets(): Array.NonEmptyReadonlyArray<Caret> {
        const { source, text, offset } = this.paragraph;
        const stops = Array.flatMap(
            Array.sortWith(this.placed(), ({ run }) => this.runs.indexOf(run), Order.Number),
            ({ run, glyphs, ...edges }): Array.NonEmptyReadonlyArray<Caret> => {
                const { level, span } = run;
                const direction = TextDirection.ofLevel(level);
                const [start, end] = TextDirection.toVisual(direction, edges.left, edges.right);
                const inner = Span.graphemes(source, span).slice(0, -1).map(Struct.get('end'));
                const from = offset(span.start);
                const xs = Run.$match(run, {
                    Inline: () => [],
                    Shaped: ({ shaped }) => {
                        const held = caretStops(shaped, glyphs, direction);
                        const [rest, aligned] = Array.mapAccum(text.slice(from, offset(span.end)).split(''), shaped.span.start, (scan, unit) => {
                            const found = shaped.text.indexOf(unit, scan);
                            return [found + 1, found] as const;
                        });
                        return inner.map((boundary) => held.findLast((stop) => stop.offset <= (aligned[offset(boundary) - from] ?? rest))?.x ?? start);
                    },
                });
                return [{ offset: span.start, x: start, level }, ...Array.zipWith(inner, xs, (boundary, x) => ({ offset: boundary, x, level })), { offset: span.end, x: end, level }];
            },
        );
        return Array.dedupeWith(stops, (before, after) => before.offset === after.offset && before.level === after.level);
    }
    hit(x: number): { readonly offset: number; readonly affinity: 'before' | 'after' } {
        const cells = CELLS(this);
        return Array.match(cells, {
            onEmpty: () => ({ offset: this.span.start, affinity: 'after' }),
            onNonEmpty: (held) => {
                const [before, after] = Array.min(
                    held,
                    Order.mapInput(Order.Number, ([one, other]: readonly [Caret, Caret]) => Math.max(Math.min(one.x, other.x) - x, 0, x - Math.max(one.x, other.x))),
                );
                return Math.abs(x - before.x) <= Math.abs(x - after.x) ? { offset: before.offset, affinity: 'after' } : { offset: after.offset, affinity: 'before' };
            },
        });
    }
    selection(span: Span): readonly Sides[] {
        const cells = CELLS(this).map(([before, after]) => ({ start: Math.min(before.x, after.x), end: Math.max(before.x, after.x), selected: span.overlaps(Span.between(before.offset, after.offset)) }));
        const visual = Array.sortWith(
            cells.filter(({ start, end }) => start < end),
            Struct.get('start'),
            Order.Number,
        );
        return Array.match(visual, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((one, other) => one.selected === other.selected) }).flatMap((group) => (Array.headNonEmpty(group).selected ? [{ start: Array.headNonEmpty(group).start, end: Array.lastNonEmpty(group).end }] : []));
    }

    emphasize(mark: string, position: keyof typeof MARKS = 'over') {
        const cells = CELLS(this).filter(([before, after]) => Iterator.from(this.paragraph.source.slice(before.offset, after.offset)).some((character) => !UNMARKED.test(character) || SYMBOLS.has(character.normalize('NFKD'))));
        return shapedRuns(this).flatMap(({ shaped: { font, size }, span }) => {
            const drawn = font.restyle(CharacterStyle.make({ size: size * MARK, features: { ruby: 1 } })).shape(mark);
            const centered = new ShapedText({ ...drawn, glyphs: drawn.glyphs.map((glyph) => ({ ...glyph, xOffset: glyph.xOffset - drawn.advance() / 2, yOffset: glyph.yOffset + MARKS[position](font.metrics) * size })) });
            return cells.filter(([before]) => span.contains(before.offset)).map(([before, after]) => ({ x: (before.x + after.x) / 2, mark: centered }));
        });
    }
    along(path: Path, { start = 0, side = 'left' }: { readonly start?: number; readonly side?: 'left' | 'right' } = {}) {
        const measure = PathMeasure.of(side === 'left' ? path : path.reverse());
        const frame = (distance: number) => {
            const on = Number.clamp(distance, { minimum: 0, maximum: measure.length });
            return Option.flatMap(measure.at(on), ({ point, tangent }) => Option.map(tangent, (unit) => ({ origin: Point.add(point, Point.scale(unit, distance - on)), unit, normal: Point.of(unit.y, -unit.x) })));
        };
        const place = ({ origin, unit, normal }: Option.Option.Value<ReturnType<typeof frame>>, { x, y }: Point) => Point.add(origin, Point.add(Point.scale(unit, x), Point.scale(normal, y)));
        const items = this.placed().flatMap(({ run, left, glyphs }) =>
            Run.$match(run, {
                Shaped: ({ shaped }) => {
                    const graphemes = Span.locate(Span.graphemes(shaped.text, shaped.span).map((span) => ({ span })));
                    return glyphs.map(({ glyph, cluster, pen, xAdvance, xOffset, yOffset, scale }) => ({ run, glyph: Option.some(glyph), pen: start + pen.x, advance: xAdvance, offset: Point.of(xOffset, yOffset), scale: Point.scale(scale, shaped.size), character: Option.getOrUndefined(graphemes.at(cluster)) }));
                },
                Inline: ({ box, span }) => [{ run, glyph: Option.none<number>(), pen: start + left, advance: box.width, offset: Point.zero, scale: Point.of(1, 1), character: { span } }],
            }),
        );
        return Array.match(items, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((one, other) => one.character === other.character) }).flatMap((character) => {
            const mid = (Array.headNonEmpty(character).pen + Array.lastNonEmpty(character).pen + Array.lastNonEmpty(character).advance) / 2;
            return Option.liftPredicate(mid, Number.between({ minimum: 0, maximum: measure.length }))
                .pipe(Option.flatMap(frame), Option.toArray)
                .flatMap((at) =>
                    character.map(({ run, glyph, pen, offset, scale }) => {
                        const local = (point: Point) => Point.of(pen - mid + offset.x + point.x * scale.x, offset.y + point.y * scale.y);
                        const placed = place(at, local(Point.zero));
                        return {
                            run,
                            glyph,
                            transform: Transform.make({ a: at.unit.x * scale.x, b: at.unit.y * scale.x, c: at.normal.x * scale.y, d: at.normal.y * scale.y, e: placed.x, f: placed.y }),
                            warp: (point: Point) => {
                                const moved = local(point);
                                return Option.match(frame(mid + moved.x), { onNone: () => place(at, moved), onSome: (here) => place(here, Point.of(0, moved.y)) });
                            },
                        };
                    }),
                );
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const CELLS = Function.memoize((line: Line) => Array.window(line.carets(), 2).filter(([before, after]) => before.offset < after.offset));
const shapedRuns = (line: Line) => line.placed().flatMap(({ run, left, right }) => (Run.$is('Shaped')(run) ? [{ ...run, left, right }] : []));
const caretStops = (shaped: ShapedText, placed: ReturnType<ShapedText['placed']>, direction: TextDirection) =>
    shaped.clusters().flatMap(({ span, indices }) => {
        const cell = Array.sort(indices, Order.Number).map((index) => Array.getUnsafe(placed, index));
        const leading = cell.at(0);
        const trailing = cell.at(-1);
        const [first, last] = TextDirection.toVisual(direction, leading?.pen.x ?? 0, (trailing?.pen.x ?? 0) + (trailing?.xAdvance ?? 0));
        const graphemes = Span.graphemes(shaped.text, span);
        const stated = (graphemes.length > 1 ? cell : []).map(({ glyph, pen, xOffset, scale }) =>
            Array.sortWith(
                shaped.font.ligatureCarets(glyph).map((caret) => pen.x + xOffset + caret * shaped.size * scale.x),
                (caret) => Math.abs(caret - first),
                Order.Number,
            ),
        );
        const carets = stated.find((held) => held.length === graphemes.length - 1) ?? [];
        return graphemes.map((grapheme, index) => ({ offset: grapheme.start, x: carets[index - 1] ?? first + ((last - first) * index) / graphemes.length }));
    });
// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
