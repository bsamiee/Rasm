import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Data, Effect, Match, Number, Option, Order, Predicate, Schema, Struct } from 'effect';
import { lineWidthAt } from 'justif/core';
import { Line } from '#/composition/line';
import { Drawing } from '#/drawing';
import type { FontInstance } from '#/font/instance';
import type { Paragraph } from '#/paragraph';
import type { ParagraphStyle } from '#/style/paragraph';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const ROUNDING = Math.sqrt(globalThis.Number.EPSILON);
const STARTS = { anywhere: { column: false, frame: false }, column: { column: true, frame: false }, frame: { column: true, frame: true } } as const satisfies Record<ParagraphStyle['keep']['start'], Record<'column' | 'frame', boolean>>;
const GRID = { none: () => false, all: () => true, first: (index: number) => index === 0 } as const satisfies Record<ParagraphStyle['grid'], (index: number) => boolean>;
const SHARES = { center: 0.5, bottom: 1 } as const;
const BASELINES = {
    ascent: (font: FontInstance) => {
        const { typo, horizontal } = font.metrics;
        const { ascender } = Option.getOrElse(typo, () => horizontal);
        return font.face.glyph(0x6c_34).pipe(
            Option.flatMap(() => font.height(0x64)),
            Option.getOrElse(() => ascender),
        );
    },
    'cap-height': (font: FontInstance) => font.aspect('cap-height'),
    'x-height': (font: FontInstance) => font.aspect('ex-height'),
    'em-box': (font: FontInstance) => {
        const { ideographic } = font.metrics;
        const centered = Option.match(font.face.glyph(0x6c_34), { onNone: () => (font.aspect('cap-height') + 1) / 2, onSome: () => font.metrics.emBox().ascender });
        return Option.match(ideographic, { onNone: () => centered, onSome: Struct.get('ascender') });
    },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Slot = { readonly paragraph: Paragraph; readonly place: { readonly paragraph: number; readonly index: number }; readonly line: Line; readonly lines: number; readonly previous: ParagraphStyle | undefined; readonly widest: number };
type Band = { readonly left: number; readonly width: number };
type PlacedLine = { readonly slot: Slot; readonly baseline: number; readonly band: Band };
type Widths = readonly (readonly number[])[];
type Reason = 'widow' | 'orphan' | 'keep' | 'overfull';
const Options = Schema.Struct({
    box: Box,
    columns: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(1))),
    gap: Box.Extent.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(0))),
    ...Struct.Record(['grow', 'balance'], Schema.Boolean.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(false)))),
    firstBaseline: Schema.Union([Schema.Literals([...Struct.keys(BASELINES), 'leading']), Schema.Finite]).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed('ascent'))),
    minimumFirstBaseline: Box.Extent.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(0))),
    grid: Schema.OptionFromOptionalKey(Schema.Struct({ increment: Schema.Finite.check(Schema.isGreaterThan(0)), start: Schema.Finite })),
    verticalJustification: Schema.Union([Schema.Literals(['top', ...Struct.keys(SHARES)]), Schema.Struct({ paragraphSpacing: Box.Extent })]).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed('top'))),
    exclusions: Schema.Array(Schema.toType(Region)).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed([]))),
});
class TextFrame extends Data.Class<{
    readonly columns: Array.NonEmptyReadonlyArray<{ readonly box: Box; readonly lines: readonly (Slot['place'] & { readonly line: Line; readonly baseline: number })[] }>;
    readonly overflow: Option.Option<Slot['place']>;
    readonly violations: readonly (Slot['place'] & { readonly reason: Reason; readonly isMoved: boolean })[];
}> {
    static readonly Options = Options;
    static readonly of = (paragraphs: Array.NonEmptyReadonlyArray<Paragraph>, frames: Array.NonEmptyReadonlyArray<(typeof Options)['Encoded']>) => {
        const thread = decodeThread(frames);
        const direction = Array.headNonEmpty(paragraphs).bidi.base();
        const widest = paragraphs.map((paragraph) => paragraph.measure(0).width);
        const flow = (widths: Widths, prior?: { readonly widths: Widths; readonly composed: readonly Array.NonEmptyReadonlyArray<Line>[] }) => {
            const composed = Array.map(paragraphs, (paragraph, paragraphIndex) => {
                const row = Array.getUnsafe(widths, paragraphIndex);
                const previousLines = prior !== undefined && holds(Array.getUnsafe(prior.widths, paragraphIndex))(row) ? prior.composed[paragraphIndex] : undefined;
                return previousLines ?? paragraph.compose(row);
            });
            const slots = Array.flatMap(composed, (lines, paragraphIndex) =>
                Array.map(lines, (line, index): Slot => ({ paragraph: Array.getUnsafe(paragraphs, paragraphIndex), place: { paragraph: paragraphIndex, index }, line, lines: lines.length, previous: paragraphs[paragraphIndex - 1]?.style, widest: Array.getUnsafe(widest, paragraphIndex) })),
            );
            const [, layouts] = Array.mapAccum(thread, slots, (rest: readonly Slot[], options) => {
                const until = rest.findIndex(({ paragraph, place }, index) => index > 0 && place.index === 0 && STARTS[paragraph.style.keep.start].frame);
                const frame = fill(options, direction, until === -1 ? rest : rest.slice(0, until));
                const left = rest.slice(frame.lineCount);
                return [left, { ...frame, overflow: Option.map(Array.head(left), Struct.get('place')) }] as const;
            });
            return { composed, layouts };
        };
        const settle = (widths: Widths, visitedWidths: readonly Widths[], prior?: Parameters<typeof flow>[1]): ReturnType<typeof flow>['layouts'] => {
            const { composed, layouts } = flow(widths, prior);
            const bands = new Map(layouts.flatMap(({ columns }) => columns.flatMap(({ placedLines }) => placedLines.map(({ slot, band }) => [slot.line, band.width] as const))));
            const tight = composed.map((lines, paragraphIndex) => lines.map((line, index) => bands.get(line) ?? lineWidthAt(Array.getUnsafe(widths, paragraphIndex), index)));
            const next = visitedWidths.some(same(tight)) ? tight.map((row, paragraphIndex) => row.map((value, index) => Math.min(value, lineWidthAt(Array.getUnsafe(widths, paragraphIndex), index)))) : tight;
            return same(next)(widths) ? layouts : settle(next, [widths, ...visitedWidths], { widths, composed });
        };
        const initial = widthOf(Array.headNonEmpty(thread));
        return Array.map(
            settle(
                paragraphs.map(() => [initial]),
                [],
            ),
            ({ box, columns, overflow, violations }) =>
                new TextFrame({
                    columns: Array.map(columns, ({ left, placedLines }) => ({ box: Box.make({ ...box, x: left }), lines: placedLines.map(({ slot, baseline, band }) => ({ ...slot.place, line: new Line({ ...slot.line, offset: slot.line.offset + band.left - left }), baseline: box.y + baseline })) })),
                    overflow,
                    violations,
                }),
        );
    };
    static readonly rows = (rows: readonly Array.NonEmptyReadonlyArray<TextFrame>[]) => {
        const [height, tops] = Array.mapAccum(rows, 0, (top, cells) => {
            const tallest = Number.ReducerMax.combineAll(cells.map((frame) => Array.headNonEmpty(frame.columns).box.height));
            return [top + tallest, { top, height: tallest }] as const;
        });
        return { rows: tops, height };
    };

    get drawing() {
        return Drawing.concat(...this.columns.flatMap(({ box, lines }) => lines.map(({ line, baseline }) => line.drawing.place(Point.of(box.x, baseline), 'down'))));
    }
    hit({ x, y }: Point) {
        const beyond = (value: number, low: number, high: number) => Math.max(low - value, 0, value - high);
        const candidates = this.columns.flatMap(({ box, lines }) => lines.map(({ line, baseline, ...place }) => ({ line, box, place, horizontal: beyond(x, box.minX, box.maxX), vertical: beyond(y, baseline - line.ascent, baseline + line.descent) })));
        return Option.map(Option.liftPredicate(candidates, Array.isArrayNonEmpty), (lines) => {
            const { place, line, box } = Array.min(lines, Order.Struct({ horizontal: Order.Number, vertical: Order.Number }));
            return { ...place, ...line.hit(x - box.x) };
        });
    }
    selection(paragraph: number, span: Span): readonly Box[] {
        return this.columns.flatMap(({ box, lines }) => lines.flatMap(({ line, baseline, paragraph: own }) => (own === paragraph ? line.selection(span).map(({ start, end }) => Box.make({ x: box.x + start, y: baseline - line.ascent, width: end - start, height: line.ascent + line.descent })) : [])));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeThread = Schema.decodeSync(Schema.NonEmptyArray(Options));
const widthOf = ({ box, columns, gap }: Pick<typeof Options.Type, 'box' | 'columns' | 'gap'>) => Math.max(0, (box.width + gap) / columns - gap);
const bisect = (low: number, high: number, holds: (probe: number) => boolean): readonly [number, number] => {
    const middle = (low + high) / 2;
    const half = () => (holds(middle) ? ([low, middle] as const) : ([middle, high] as const));
    return high - low > ROUNDING * Math.max(1, high) ? bisect(...half(), holds) : [low, high];
};
const greatest = (target: number, exceeds: (amount: number) => boolean) => {
    const [low, high] = bisect(0, target, exceeds);
    return exceeds(high) ? low : high;
};
const holds = (tried: readonly number[]) => (row: readonly number[]) => row.every((value, index) => value === lineWidthAt(tried, index));
const same = (state: Widths) => (tried: Widths) => state.every((row, index) => holds(Array.getUnsafe(tried, index))(row));
const penalty = ({ paragraph, place: { index }, lines, previous }: Slot): Reason | undefined => {
    const ends = Match.valueTags(paragraph.style.keep.lines, { None: () => [], Together: () => ['keep' as const], Ends: ({ start, end }) => [...(index < start ? ['orphan' as const] : []), ...(lines - index < end ? ['widow' as const] : [])] });
    const reasons = index > 0 ? ends : [];
    return [...(index < (previous?.keep.next ?? 0) ? ['keep' as const] : []), ...reasons][0];
};
const firstBaseline = ({ firstBaseline: rule, minimumFirstBaseline }: typeof Options.Type, { paragraph, line }: Slot) => {
    const content = Span.between(paragraph.offset(line.span.start), paragraph.offset(line.span.end));
    const highest = (height: (font: FontInstance) => number) => {
        const heights = paragraph.items.flatMap((item) => (item._tag === 'Text' && item.span.overlaps(content) ? [height(item.shaped.font) * item.shaped.size] : []));
        return heights.length === 0 ? line.ascent : Number.ReducerMax.combineAll(heights);
    };
    const baselineOf = (name: keyof typeof BASELINES | 'leading') => (name === 'leading' ? line.ascent + line.descent : highest(BASELINES[name]));
    return Math.max(minimumFirstBaseline, Predicate.isNumber(rule) ? rule : baselineOf(rule));
};
const place = (options: typeof Options.Type, left: number) => {
    const { box, grid, exclusions } = options;
    const width = widthOf(options);
    const obstacles = exclusions.flatMap((exclusion) => Option.toArray(exclusion.bounds()).map((bounds) => ({ exclusion, bounds })));
    const aligned = ({ paragraph, place: { index } }: Slot) => Option.filter(grid, () => GRID[paragraph.style.grid](index));
    const blocked = ({ line }: Slot, baseline: number) => {
        const strip = Box.make({ x: left, y: box.y + baseline - line.ascent, width, height: line.ascent + line.descent });
        const region = Region.of(Path.fromShape(Path.Shape.cases.Rect.make(strip)));
        return Array.sortWith(
            obstacles.filter(({ bounds }) => bounds.intersects(strip)).flatMap(({ exclusion }) => Option.toArray(exclusion.combine(region, 'intersection').bounds())),
            Struct.get('minX'),
            Order.Number,
        );
    };
    const band = (slot: Slot, baseline: number): Band => {
        const [edge, gaps] = Array.mapAccum(obstacles.length === 0 ? [] : blocked(slot, baseline), left, (cursor, { minX, maxX }) => [Math.max(cursor, maxX), { left: cursor, width: minX - cursor }] as const);
        return Array.max(Array.append(gaps, { left: edge, width: left + width - edge }), Order.mapInput(Order.Number, Struct.get('width')));
    };
    const placeLine = (slot: Slot, natural: number): PlacedLine => {
        const { indent } = slot.paragraph.style;
        const baseline = Option.match(aligned(slot), { onNone: () => natural, onSome: ({ increment, start }) => start + Math.max(0, Math.ceil((natural - start) / increment - ROUNDING)) * increment });
        const free = band(slot, baseline);
        const least = Math.min(width, slot.widest + indent.start + indent.end + (slot.place.index === 0 ? indent.first : 0));
        return free.width >= least ? { slot, baseline, band: free } : placeLine(slot, baseline + slot.line.ascent + slot.line.descent);
    };
    const walk = (slots: readonly Slot[], { height, shift }: { readonly height: number; readonly shift: number }) =>
        Array.unfold({ index: 0, above: Option.none<PlacedLine>() }, ({ index, above }) =>
            Option.flatMap(Array.get(slots, index), (slot) => {
                const { space, keep } = slot.paragraph.style;
                const opening = slot.place.index === 0;
                const natural = Option.match(above, { onNone: () => shift + firstBaseline(options, slot), onSome: ({ baseline, slot: prior }) => baseline + prior.line.descent + slot.line.ascent + (opening ? prior.paragraph.style.space.after + space.before : 0) });
                const placedLine = placeLine(slot, natural);
                return Option.isNone(above) || (placedLine.baseline <= height && !(opening && STARTS[keep.start].column)) ? Option.some([placedLine, { index: index + 1, above: Option.some(placedLine) }] as const) : Option.none();
            }),
        );
    return { aligned, blocked, band, walk };
};
const distribute = (options: typeof Options.Type, height: number, { left, placedLines }: { readonly left: number; readonly placedLines: readonly PlacedLine[] }): readonly PlacedLine[] => {
    const { box, verticalJustification } = options;
    const { aligned, blocked, band, walk } = place(options, left);
    const last = (lines: readonly PlacedLine[], otherwise: number) => lines.at(-1)?.baseline ?? otherwise;
    const slack = Math.max(0, height - last(placedLines, height));
    const slots = placedLines.map(Struct.get('slot'));
    const stepped = (amount: number, gridSlots: readonly Slot[]) => Option.match(Option.firstSomeOf(gridSlots.map(aligned)), { onNone: () => amount, onSome: ({ increment }) => Math.floor(amount / increment + ROUNDING) * increment });
    const shifted = (fraction: number) => {
        const shiftLines = (shift: number) => walk(slots, { height: Infinity, shift });
        const solved = greatest(slack, (shift) => (1 - fraction) * shift > fraction * (height - last(shiftLines(shift), 0)));
        return shiftLines(stepped(solved, slots));
    };
    const spreadLines = (between: number) => {
        const opens = slots.slice(1).map(({ place: { index } }) => index === 0);
        const opened = opens.filter(Boolean).length;
        const spread = (total: number) => {
            const paragraphSpace = Math.min(between * opened, total);
            const shifts = Array.scan(opens, 0, (shift, opening) => shift + (total - paragraphSpace) / opens.length + (opening ? paragraphSpace / opened : 0));
            return Array.zipWith(placedLines, shifts, (placedLine, shift) => ({ ...placedLine, baseline: placedLine.baseline + shift }));
        };
        const fit = (total: number): number => {
            const displacedIndex = Array.findFirstIndex(spread(total), ({ slot, baseline, band: previousBand }) => {
                const free = band(slot, baseline);
                return free.left !== previousBand.left || free.width !== previousBand.width;
            });
            const lower = (index: number) => {
                const { slot, baseline } = Array.getUnsafe(placedLines, index);
                const tops = blocked(slot, Array.getUnsafe(spread(total), index).baseline).map(({ minY }) => minY - box.y - slot.line.descent);
                const ceiling = tops.length === 0 ? baseline : Number.ReducerMin.combineAll(tops);
                return fit(greatest(total, (amount) => Array.getUnsafe(spread(amount), index).baseline > ceiling));
            };
            return Option.match(displacedIndex, { onNone: () => total, onSome: lower });
        };
        return spread(fit(stepped(slack, slots.slice(-1))));
    };
    const justifyLines = (justification: (typeof Options.Type)['verticalJustification']) => (Predicate.isObject(justification) ? spreadLines(justification.paragraphSpacing) : shifted(justification === 'top' ? 0 : SHARES[justification]));
    return verticalJustification === 'top' ? placedLines : justifyLines(verticalJustification);
};
const fill = (options: typeof Options.Type, direction: TextDirection, slots: readonly Slot[]) => {
    const { box, columns, gap, grow, balance } = options;
    const lefts = Array.makeBy(columns, (column) => box.x + TextDirection.toVisual(direction, column, columns - 1 - column)[0] * (widthOf(options) + gap));
    const fillTo = (height: number) => {
        const [lineCount, columnLayouts] = Array.mapAccum(lefts, 0, (from, left) => {
            const placedLines = place(options, left).walk(slots.slice(from), { height, shift: 0 });
            const next = slots[from + placedLines.length];
            const reason = next === undefined || (next.place.index === 0 && STARTS[next.paragraph.style.keep.start].column) ? undefined : penalty(next);
            const keptCount =
                reason === undefined
                    ? 0
                    : Math.max(
                          0,
                          placedLines.findLastIndex(({ slot }) => penalty(slot) === undefined),
                      );
            const keptLines = keptCount > 0 ? placedLines.slice(0, keptCount) : placedLines;
            const nextSlot = keptCount > 0 ? placedLines[keptCount]?.slot : next;
            const [first] = placedLines;
            const violations = [...(first !== undefined && first.baseline > height ? [{ ...first.slot.place, reason: 'overfull' as const, isMoved: false }] : []), ...(reason !== undefined && nextSlot !== undefined ? [{ ...nextSlot.place, reason, isMoved: keptCount > 0 }] : [])];
            return [from + keptLines.length, { left, placedLines: keptLines, violations }] as const;
        });
        return { lineCount, columnLayouts, bottom: Number.ReducerMax.combineAll([0, ...columnLayouts.map(({ placedLines }) => placedLines.at(-1)?.baseline ?? 0)]) };
    };
    const takes = (target: number) => (height: number) => {
        const { lineCount, bottom } = fillTo(height);
        return lineCount >= target && bottom <= height;
    };
    const height = grow ? Math.max(box.height, fillTo(bisect(0, fillTo(Infinity).bottom, takes(slots.length))[1]).bottom) : box.height;
    const { lineCount, columnLayouts } = fillTo(balance ? bisect(0, height, takes(fillTo(height).lineCount))[1] : height);
    return { lineCount, box: { ...Struct.pick(box, ['y']), width: widthOf(options), height }, violations: columnLayouts.flatMap(Struct.get('violations')), columns: Array.map(columnLayouts, ({ left, placedLines }) => ({ left, placedLines: distribute(options, height, { left, placedLines }) })) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextFrame };
