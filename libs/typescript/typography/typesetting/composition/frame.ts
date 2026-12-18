import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Function, Match, Option, Order, Schema, Struct } from 'effect';
import { lineWidthAt } from 'justif/core';
import { Line } from '#/composition/line';
import { Paragraph } from '#/composition/paragraph';
import type { Face } from '#/font/face';
import type { Metrics } from '#/font/metrics';
import type { ParagraphStyle } from '#/style/paragraph';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Slot = { readonly paragraph: number; readonly index: number; readonly line: Line; readonly lines: number };
type Band = { readonly left: number; readonly width: number };
type Placed = { readonly slot: Slot; readonly baseline: number; readonly band: Band };
type Widths = readonly (readonly number[])[];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROUNDING = Math.sqrt(Number.EPSILON);
const STARTS = { anywhere: { column: false, frame: false }, column: { column: true, frame: false }, frame: { column: true, frame: true } } as const satisfies Record<ParagraphStyle['keep']['start'], Record<'column' | 'frame', boolean>>;
const GRID = { none: () => false, all: () => true, first: (index: number) => index === 0 } as const satisfies Record<ParagraphStyle['grid'], (index: number) => boolean>;
const WRITING = {
    roman: { ascent: ({ extents }: Metrics) => Option.getOrElse(extents.typo, () => extents.horizontal).ascender, emBox: (metrics: Metrics, face: Face) => (Option.getOrElse(metrics.capHeight, () => face.aspect('cap-height')) + 1) / 2 },
    ideographic: { ascent: (metrics: Metrics, face: Face): number => Option.getOrElse(face.height(0x64), () => WRITING.roman.ascent(metrics)), emBox: (metrics: Metrics) => metrics.emBox().ascender },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class Position extends Schema.Opaque<Position>()(Schema.Struct({ paragraph: Schema.Natural, line: Schema.Natural })) {}
const Reason = Schema.TaggedUnion({ Widow: {}, Orphan: {}, Kept: {}, Overfull: {} });
const FirstBaseline = Schema.TaggedUnion({ Ascent: {}, CapHeight: {}, XHeight: {}, EmBox: {}, Leading: {}, Fixed: { offset: Schema.Finite } });
const Vertical = Schema.TaggedUnion({ Top: {}, Center: {}, Bottom: {}, Justified: { limit: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))) } });

class Frame extends Schema.Class<Frame, { readonly brand: unique symbol }>('Frame')({
    columns: Schema.NonEmptyArray(Schema.Struct({ box: Box, lines: Schema.Array(Schema.Struct({ paragraph: Schema.Natural, index: Schema.Natural, line: Line, baseline: Schema.Finite })) })),
    overflow: Schema.OptionFromOptionalKey(Position),
    verdicts: Schema.Array(Schema.Struct({ ...Position.fields, reason: Reason, moved: Schema.Boolean })),
}) {
    static readonly Setting = Schema.Struct({
        box: Box,
        columns: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
        gap: Box.Extent,
        ...Struct.Record(['grow', 'balance'], Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)))),
        firstBaseline: FirstBaseline.pipe(Schema.withConstructorDefault(Effect.succeed(FirstBaseline.cases.Ascent.make({})))),
        minimum: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
        grid: Schema.OptionFromOptionalKey(Schema.Struct({ increment: Schema.Finite.check(Schema.isGreaterThan(0)), start: Schema.Finite })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        vertical: Vertical.pipe(Schema.withConstructorDefault(Effect.succeed(Vertical.cases.Top.make({})))),
        exclusions: Schema.Array(Region).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    });
    static readonly of = (paragraphs: Array.NonEmptyReadonlyArray<Paragraph>, thread: Array.NonEmptyReadonlyArray<typeof Frame.Setting.Type>) => {
        const direction = Array.headNonEmpty(paragraphs).bidi.base();
        const styleOf = ({ paragraph }: Slot) => Array.getUnsafe(paragraphs, paragraph).style;
        const forced = (slot: Slot) => slot.index === 0 && STARTS[styleOf(slot).keep.start].column;
        const widest = paragraphs.map((paragraph) => paragraph.measure(0).width);
        const faces = Function.memoize(({ paragraph, line }: Slot) => {
            const { items, offset } = Array.getUnsafe(paragraphs, paragraph);
            const runs = line.runs.map(({ source, span }) => ({ source, span: Span.make({ start: offset(span.start), end: offset(span.end) }) }));
            return items.filter(Paragraph.Item.$is('Text')).filter(({ source, span }) => runs.some((run) => run.source === source && run.span.overlaps(span)));
        });
        const highest = (slot: Slot, metric: (metrics: Metrics, face: Face) => number) =>
            Array.match(faces(slot), {
                onEmpty: () => slot.line.ascent,
                onNonEmpty: (texts) =>
                    Array.max(
                        Array.map(texts, ({ shaping }) => metric(shaping.font.metrics, shaping.face) * shaping.style.size),
                        Order.Number,
                    ),
            });
        const layout = (widths: Widths) => {
            const composed = paragraphs.map((paragraph, at) => paragraph.compose(Array.getUnsafe(widths, at)));
            const slots = composed.flatMap((lines, paragraph) => lines.map((line, index): Slot => ({ paragraph, index, line, lines: lines.length })));
            const [, frames] = Array.mapAccum(thread, 0, (start, setting) => {
                const { box, gap, grid, exclusions } = setting;
                const width = columnOf(setting);
                const end = start + Array.takeWhile(slots.slice(start), (slot, at) => at === 0 || slot.index > 0 || !STARTS[styleOf(slot).keep.start].frame).length;
                const aligned = (slot: Slot) => (Option.isSome(grid) && GRID[styleOf(slot).grid](slot.index) ? grid : Option.none());
                const obstacles = exclusions.flatMap((exclusion) =>
                    exclusion.bounds().pipe(
                        Option.map((bounds) => ({ exclusion, bounds })),
                        Option.toArray,
                    ),
                );
                const blocked = (left: number, { slot, baseline }: Pick<Placed, 'slot' | 'baseline'>) => {
                    const strip = Box.make({ x: left, y: box.y + baseline - slot.line.ascent, width, height: slot.line.ascent + slot.line.descent });
                    return Array.sortWith(
                        obstacles.filter(({ bounds }) => bounds.intersects(strip)).flatMap(({ exclusion }) => Option.toArray(exclusion.combine(Region.of(Path.fromShape(Path.Shape.cases.Rect.make(strip))), 'intersection').bounds())),
                        Struct.get('minX'),
                        Order.Number,
                    );
                };
                const band = (left: number, placed: Pick<Placed, 'slot' | 'baseline'>): Band =>
                    Array.match(blocked(left, placed), {
                        onEmpty: () => ({ left, width }),
                        onNonEmpty: (spans) => {
                            const [edge, gaps] = Array.mapAccum(spans, left, (cursor, { minX, maxX }) => [Math.max(cursor, maxX), { left: cursor, width: minX - cursor }] as const);
                            return Array.max(Array.append(gaps, { left: edge, width: left + width - edge }), Order.mapInput(Order.Number, Struct.get('width')));
                        },
                    });
                const seat = (left: number, slot: Slot, natural: number): Placed => {
                    const baseline = Option.match(aligned(slot), { onNone: () => natural, onSome: ({ increment, start: origin }) => origin + Math.max(0, Math.ceil((natural - origin) / increment - ROUNDING)) * increment });
                    const free = band(left, { slot, baseline });
                    const { indent } = styleOf(slot);
                    return free.width >= Math.min(width, Array.getUnsafe(widest, slot.paragraph) + indent.start + indent.end + (slot.index === 0 ? indent.first : 0)) ? { slot, baseline, band: free } : seat(left, slot, baseline + slot.line.ascent + slot.line.descent);
                };
                const walk = (left: number, from: number, { until, height, shift }: { readonly until: number; readonly height: number; readonly shift: number }) =>
                    Array.unfold({ at: from, above: Option.none<Placed>() }, ({ at, above }) =>
                        (at < until ? Array.get(slots, at) : Option.none()).pipe(
                            Option.flatMap((slot) => {
                                const placed = seat(
                                    left,
                                    slot,
                                    Option.match(above, {
                                        onNone: () =>
                                            shift +
                                            Math.max(
                                                setting.minimum,
                                                FirstBaseline.match(setting.firstBaseline, {
                                                    Ascent: () => highest(slot, (metrics, face) => WRITING[writing(face)].ascent(metrics, face)),
                                                    CapHeight: () => highest(slot, ({ capHeight }, face) => Option.getOrElse(capHeight, () => face.aspect('cap-height'))),
                                                    XHeight: () => highest(slot, ({ xHeight }, face) => Option.getOrElse(xHeight, () => face.aspect('ex-height'))),
                                                    EmBox: () => highest(slot, (metrics, face) => Option.match(metrics.extents.ideographic, { onSome: Struct.get('ascender'), onNone: () => WRITING[writing(face)].emBox(metrics, face) })),
                                                    Leading: () => slot.line.ascent + slot.line.descent,
                                                    Fixed: Struct.get('offset'),
                                                }),
                                            ),
                                        onSome: (prior) => prior.baseline + prior.slot.line.descent + slot.line.ascent + (slot.index === 0 ? styleOf(prior.slot).space.after + styleOf(slot).space.before : 0),
                                    }),
                                );
                                return Option.isNone(above) || (placed.baseline <= height && !forced(slot)) ? Option.some([placed, { at: at + 1, above: Option.some(placed) }] as const) : Option.none();
                            }),
                        ),
                    );
                const fill = (height: number) => {
                    const [next, columns] = Array.mapAccum(
                        Array.makeBy(setting.columns, (column) => box.x + TextDirection.toVisual(direction, column, setting.columns - 1 - column)[0] * (width + gap)),
                        start,
                        (from, left) => {
                            const placed = walk(left, from, { until: end, height, shift: 0 });
                            const stop = from + placed.length;
                            const breach = Option.filter(Array.get(slots, stop), (slot) => stop < end && !forced(slot)).pipe(Option.flatMap((slot) => Option.map(penalty(paragraphs, slot), (reason) => ({ slot, reason }))));
                            const moved = Option.flatMap(breach, ({ reason }) =>
                                Option.map(
                                    Array.findLastIndex(placed.slice(1), ({ slot }) => Option.isNone(penalty(paragraphs, slot))),
                                    (at) => ({ at: at + 1, slot: Array.getUnsafe(placed, at + 1).slot, reason }),
                                ),
                            );
                            const lines = placed.slice(0, Option.match(moved, { onNone: () => placed.length, onSome: Struct.get('at') }));
                            const verdicts = [
                                ...Array.head(placed).pipe(
                                    Option.filter(({ baseline }) => baseline > height),
                                    Option.map(({ slot }) => ({ slot, reason: Reason.cases.Overfull.make({}), moved: false })),
                                    Option.toArray,
                                ),
                                ...Option.match(moved, { onNone: () => Option.toArray(breach).map((held) => ({ ...held, moved: false })), onSome: ({ slot, reason }) => [{ slot, reason, moved: true }] }),
                            ];
                            return [from + lines.length, { left, from, lines, verdicts }] as const;
                        },
                    );
                    return { next, columns, bottom: columns.reduce((bottom, { lines }) => Math.max(bottom, lines.at(-1)?.baseline ?? 0), 0) };
                };
                const holds = (target: number) => (height: number) => {
                    const filled = fill(height);
                    return filled.next >= target && filled.bottom <= height;
                };
                const height = setting.grow ? Math.max(box.height, fill(bisect(0, fill(Infinity).bottom, holds(end))[1]).bottom) : box.height;
                const filled = fill(setting.balance ? bisect(0, height, holds(fill(height).next))[1] : height);
                return [
                    filled.next,
                    {
                        setting,
                        width,
                        height,
                        next: filled.next,
                        verdicts: filled.columns.flatMap(({ verdicts }) => verdicts.map(({ slot, reason, moved }) => ({ paragraph: slot.paragraph, line: slot.index, reason, moved }))),
                        columns: Array.map(filled.columns, ({ left, from, lines }) => {
                            const slack = Math.max(0, height - Array.last(lines).pipe(Option.match({ onNone: () => height, onSome: Struct.get('baseline') })));
                            const shifted = (fraction: number) => {
                                const moved = (shift: number) => walk(left, from, { until: from + lines.length, height: Infinity, shift });
                                const solved = greatest(slack, (shift) => (1 - fraction) * shift > fraction * (height - Array.last(moved(shift)).pipe(Option.match({ onNone: () => 0, onSome: Struct.get('baseline') }))));
                                return moved(Option.firstSomeOf(lines.map(({ slot }) => aligned(slot))).pipe(Option.match({ onNone: () => solved, onSome: ({ increment }) => quantum(solved, increment) })));
                            };
                            return {
                                left,
                                lines: Vertical.match(setting.vertical, {
                                    Top: () => lines,
                                    Center: () => shifted(0.5),
                                    Bottom: () => shifted(1),
                                    Justified: ({ limit }) => {
                                        const starts = Array.window(lines, 2).map(([, { slot }]) => slot.index === 0);
                                        const opened = starts.filter(Boolean).length;
                                        const spread = (total: number) => {
                                            const given = Math.min(limit * opened, total);
                                            return Array.zipWith(
                                                lines,
                                                Array.scan(starts, 0, (shift, opening) => shift + (total - given) / starts.length + (opening ? given / opened : 0)),
                                                (placed, shift) => ({ ...placed, baseline: placed.baseline + shift }),
                                            );
                                        };
                                        const fit = (total: number): number =>
                                            Array.findFirstIndex(spread(total), (placed) => {
                                                const free = band(left, placed);
                                                return free.left !== placed.band.left || free.width !== placed.band.width;
                                            }).pipe(
                                                Option.match({
                                                    onNone: () => total,
                                                    onSome: (at) => {
                                                        const ceiling = Array.match(blocked(left, Array.getUnsafe(spread(total), at)), {
                                                            onEmpty: () => Array.getUnsafe(lines, at).baseline,
                                                            onNonEmpty: (spans) => Array.min(Array.map(spans, Struct.get('minY')), Order.Number) - box.y - Array.getUnsafe(lines, at).slot.line.descent,
                                                        });
                                                        return fit(greatest(total, (amount) => Array.getUnsafe(spread(amount), at).baseline > ceiling));
                                                    },
                                                }),
                                            );
                                        return Array.last(lines).pipe(
                                            Option.flatMap(({ slot }) => aligned(slot)),
                                            Option.match({ onNone: () => slack, onSome: ({ increment }) => quantum(slack, increment) }),
                                            fit,
                                            spread,
                                        );
                                    },
                                }),
                            };
                        }),
                    },
                ] as const;
            });
            return { composed, slots, frames };
        };
        const settle = (widths: Widths, seen: readonly Widths[]): ReturnType<typeof layout> => {
            const laid = layout(widths);
            const bands = new Map(laid.frames.flatMap(({ columns }) => columns.flatMap(({ lines }) => lines.map(({ slot, band }) => [slot.line, band.width] as const))));
            const tight = laid.composed.map((lines, at) => lines.map((line, index) => bands.get(line) ?? lineWidthAt(Array.getUnsafe(widths, at), index)));
            const next = seen.some(same(tight)) ? tight.map((row, at) => row.map((value, index) => Math.min(value, lineWidthAt(Array.getUnsafe(widths, at), index)))) : tight;
            return same(next)(widths) ? laid : settle(next, [widths, ...seen]);
        };
        const { slots, frames } = settle(
            paragraphs.map(() => [columnOf(Array.headNonEmpty(thread))]),
            [],
        );
        return Array.map(frames, ({ setting: { box }, width, height, next, verdicts, columns }) =>
            Frame.make({
                columns: Array.map(columns, ({ left, lines }) => ({
                    box: Box.make({ x: left, y: box.y, width, height }),
                    lines: lines.map(({ slot, baseline, band }) => ({ paragraph: slot.paragraph, index: slot.index, line: Line.make({ ...slot.line, offset: slot.line.offset + band.left - left }), baseline: box.y + baseline })),
                })),
                overflow: Option.map(Array.get(slots, next), ({ paragraph, index }) => Position.make({ paragraph, line: index })),
                verdicts,
            }),
        );
    };
    static readonly rows = (rows: readonly Array.NonEmptyReadonlyArray<Frame>[]) => {
        const [height, tops] = Array.mapAccum(rows, 0, (top, cells) => {
            const tallest = Array.max(
                Array.map(cells, (frame) => Array.headNonEmpty(frame.columns).box.height),
                Order.Number,
            );
            return [top + tallest, { top, height: tallest }] as const;
        });
        return { rows: tops, height };
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const writing = (face: Face): keyof typeof WRITING => (Option.isSome(face.glyph(0x6c_34)) ? 'ideographic' : 'roman');
const penalty = (paragraphs: Array.NonEmptyReadonlyArray<Paragraph>, { paragraph, index, lines }: Slot) => {
    const kept = Option.match(Array.get(paragraphs, paragraph - 1), { onNone: () => 0, onSome: ({ style }) => style.keep.next });
    const within =
        index > 0
            ? Match.valueTags(Array.getUnsafe(paragraphs, paragraph).style.keep.lines, {
                  Free: () => Option.none<typeof Reason.Type>(),
                  Together: () => Option.some(Reason.cases.Kept.make({})),
                  Ends: ({ start, end }) => Option.firstSomeOf([index < start ? Option.some(Reason.cases.Orphan.make({})) : Option.none(), lines - index < end ? Option.some(Reason.cases.Widow.make({})) : Option.none()]),
              })
            : Option.none();
    return index < kept ? Option.some(Reason.cases.Kept.make({})) : within;
};
const columnOf = ({ box, columns, gap }: typeof Frame.Setting.Type) => Math.max(0, (box.width + gap) / columns - gap);
const quantum = (total: number, increment: number) => Math.floor(total / increment + ROUNDING) * increment;
const bisect = (low: number, high: number, holds: (probe: number) => boolean): readonly [number, number] => {
    const middle = (low + high) / 2;
    return high - low > ROUNDING * Math.max(1, high) ? Function.pipe(holds(middle), (held) => bisect(held ? low : middle, held ? middle : high, holds)) : [low, high];
};
const same = (state: Widths) => (tried: Widths) => state.every((row, at) => row.every((value, index) => value === lineWidthAt(Array.getUnsafe(tried, at), index)));
const greatest = (target: number, over: (amount: number) => boolean) => {
    const [low, high] = bisect(0, target, over);
    return over(high) ? low : high;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
