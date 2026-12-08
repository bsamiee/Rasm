import { Region } from '@rasm/vector/painting/region';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Match, Option, Order, Schema, Struct } from 'effect';
import { lineWidthAt } from 'justif/core';
import { Line } from '#/composition/line';
import { Paragraph } from '#/composition/paragraph';
import type { Face } from '#/font/face';
import type { Metrics } from '#/font/metrics';
import type { ParagraphStyle } from '#/style/paragraph';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Slot = { readonly paragraph: number; readonly index: number; readonly line: Line; readonly lines: number };
type Placed = { readonly slot: Slot; readonly baseline: number };
type Widths = readonly (readonly number[])[];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROUNDING = Math.sqrt(Number.EPSILON);
const STARTS = {
    anywhere: { column: false, frame: false },
    column: { column: true, frame: false },
    frame: { column: true, frame: true },
} as const satisfies Record<ParagraphStyle['keep']['start'], Record<'column' | 'frame', boolean>>;
const GRID = { none: () => false, all: () => true, first: (index: number) => index === 0 } as const satisfies Record<ParagraphStyle['grid'], (index: number) => boolean>;

// --- [MODELS] --------------------------------------------------------------------------

class Position extends Schema.Opaque<Position>()(Schema.Struct({ paragraph: Schema.Natural, line: Schema.Natural })) {}
const Reason = Schema.TaggedUnion({ Widow: {}, Orphan: {}, Kept: {}, Overfull: {} });
const FirstBaseline = Schema.TaggedUnion({ Ascent: {}, CapHeight: {}, XHeight: {}, Leading: {}, Fixed: { offset: Schema.Finite } });
const Vertical = Schema.TaggedUnion({ Top: {}, Center: {}, Bottom: {}, Justified: { limit: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))) } });
class Setting extends Schema.Opaque<Setting>()(
    Schema.Struct({
        columns: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
        gap: Box.Extent,
        ...Struct.Record(['grow', 'balance'], Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)))),
        firstBaseline: FirstBaseline.pipe(Schema.withConstructorDefault(Effect.succeed(FirstBaseline.cases.Ascent.make({})))),
        minimum: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
        grid: Schema.OptionFromOptionalKey(Schema.Struct({ increment: Schema.Finite.check(Schema.isGreaterThan(0)), start: Schema.Finite })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        vertical: Vertical.pipe(Schema.withConstructorDefault(Effect.succeed(Vertical.cases.Top.make({})))),
        exclusions: Schema.Array(Region).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    }),
) {}

class Frame extends Schema.Class<Frame, { readonly brand: unique symbol }>('Frame')({
    columns: Schema.NonEmptyArray(Schema.Struct({ box: Box, lines: Schema.Array(Schema.Struct({ paragraph: Schema.Natural, index: Schema.Natural, line: Line, baseline: Schema.Finite })) })),
    overflow: Schema.OptionFromOptionalKey(Position),
    verdicts: Schema.Array(Schema.Struct({ ...Position.fields, reason: Reason })),
}) {
    static readonly Setting = Setting;
    static readonly of = ({ paragraphs, from = Position.make({ paragraph: 0, line: 0 }) }: { readonly paragraphs: Array.NonEmptyReadonlyArray<Paragraph>; readonly from?: Position }, box: Box, setting: Setting) => {
        const { columns: count, gap, grid } = setting;
        const width = Math.max(0, (box.width + gap) / count - gap);
        const lefts = Array.makeBy(count, (column) => box.x + Direction.toVisual(Array.headNonEmpty(paragraphs).bidi.base(), column, count - 1 - column)[0] * (width + gap));
        const styleOf = ({ paragraph }: Slot) => Array.getUnsafe(paragraphs, paragraph).style;
        const forced = (slot: Slot) => slot.index === 0 && STARTS[styleOf(slot).keep.start].column;
        const layout = (widths: Widths) => {
            const composed = paragraphs.slice(from.paragraph).map((paragraph, at) => paragraph.compose(Array.getUnsafe(widths, at)));
            const slots = composed.flatMap((lines, at) => lines.map((line, index): Slot => ({ paragraph: from.paragraph + at, index, line, lines: lines.length })));
            const opening = Option.match(Array.head(composed), { onNone: () => 0, onSome: (lines) => Math.min(from.line, lines.length) });
            const held = Array.takeWhile(slots, (slot, at) => at <= opening || slot.index > 0 || !STARTS[styleOf(slot).keep.start].frame);
            const offsets = held.map(({ paragraph, line }) => {
                const { items, offset } = Array.getUnsafe(paragraphs, paragraph);
                const highest = (metric: (metrics: Metrics, face: Face) => number) => {
                    const runs = line.runs.map(({ source, span }) => ({ source, span: Span.make({ start: offset(span.start), end: offset(span.end) }) }));
                    const faces = items.filter(Paragraph.Item.$is('Text')).filter(({ source, span }) => runs.some((run) => run.source === source && run.span.overlaps(span)));
                    return Array.match(faces, {
                        onEmpty: () => line.ascent,
                        onNonEmpty: (texts) =>
                            Array.max(
                                Array.map(texts, ({ shaping }) => metric(shaping.font.metrics, shaping.face) * shaping.style.size),
                                Order.Number,
                            ),
                    });
                };
                return Math.max(
                    setting.minimum,
                    FirstBaseline.match(setting.firstBaseline, {
                        Ascent: () => highest(({ extents }) => extents.horizontal.ascender),
                        CapHeight: () => highest(({ capHeight }, face) => Option.getOrElse(capHeight, () => face.aspect('cap-height'))),
                        XHeight: () => highest(({ xHeight }, face) => Option.getOrElse(xHeight, () => face.aspect('ex-height'))),
                        Leading: () => line.ascent + line.descent,
                        Fixed: Struct.get('offset'),
                    }),
                );
            });
            const fill = (height: number) => {
                const [next, columns] = Array.mapAccum(lefts, opening, (start) => {
                    const [, stacked] = Array.mapAccum(held.slice(start), Option.none<Placed>(), (above, slot, at) => {
                        const natural = Option.match(above, {
                            onNone: () => Array.getUnsafe(offsets, start + at),
                            onSome: ({ slot: prior, baseline }) => baseline + prior.line.descent + slot.line.ascent + (slot.index === 0 ? styleOf(prior).space.after + styleOf(slot).space.before : 0),
                        });
                        const placed = {
                            slot,
                            baseline: grid.pipe(
                                Option.filter(() => GRID[styleOf(slot).grid](slot.index)),
                                Option.match({ onNone: () => natural, onSome: ({ increment, start: origin }) => origin + Math.max(0, Math.ceil((natural - origin) / increment - ROUNDING)) * increment }),
                            ),
                        };
                        return [Option.some(placed), placed] as const;
                    });
                    const stop = Option.getOrElse(
                        Array.findFirstIndex(stacked, (placed, at) => at > 0 && (bottom(placed) > height || forced(placed.slot))),
                        () => stacked.length,
                    );
                    const moved = Array.get(stacked, stop).pipe(
                        Option.filter(({ slot }) => !forced(slot)),
                        Option.flatMap(({ slot }) => penalty(paragraphs, slot)),
                        Option.flatMap((reason) =>
                            Option.map(
                                Array.findLastIndex(stacked.slice(1, stop), ({ slot }) => Option.isNone(penalty(paragraphs, slot))),
                                (at) => ({ at: at + 1, reason }),
                            ),
                        ),
                    );
                    const lines = stacked.slice(0, Option.match(moved, { onNone: () => stop, onSome: Struct.get('at') }));
                    const verdicts = [
                        ...Array.head(stacked).pipe(
                            Option.filter((placed) => bottom(placed) > height),
                            Option.map(({ slot }) => ({ slot, reason: Reason.cases.Overfull.make({}) })),
                            Option.toArray,
                        ),
                        ...Option.toArray(moved).map(({ at, reason }) => ({ slot: Array.getUnsafe(stacked, at).slot, reason })),
                    ];
                    return [start + lines.length, { lines, verdicts }] as const;
                });
                return { next, columns, bottom: Math.max(0, ...columns.flatMap(({ lines }) => lines.map(bottom))) };
            };
            const holds = (target: number) => (height: number) =>
                Option.map(
                    Option.liftPredicate(fill(height), (filled) => filled.next >= target && filled.bottom <= height),
                    Struct.get('bottom'),
                );
            const height = setting.grow ? Math.max(box.height, lowest(0, fill(Infinity).bottom, holds(held.length))) : box.height;
            const filled = fill(setting.balance ? lowest(0, height, holds(fill(height).next)) : height);
            return {
                composed,
                height,
                overflow: Option.map(Array.get(slots, filled.next), ({ paragraph, index }) => Position.make({ paragraph, line: index })),
                verdicts: filled.columns.flatMap(({ verdicts }) => verdicts.map(({ slot, reason }) => ({ paragraph: slot.paragraph, line: slot.index, reason }))),
                columns: Array.zipWith(lefts, filled.columns, (left, { lines }) => {
                    const slack = Math.max(0, height - Math.max(0, ...lines.map(bottom)));
                    const even = (fraction: number) => () => lines.map(() => slack * fraction);
                    const shifts = Vertical.match(setting.vertical, {
                        Top: even(0),
                        Center: even(0.5),
                        Bottom: even(1),
                        Justified: ({ limit }) => {
                            const starts = Array.window(lines, 2).map(([, { slot }]) => slot.index === 0);
                            const opened = starts.filter(Boolean).length;
                            const added = Math.min(limit, slack / opened);
                            return Array.scan(starts, 0, (shift, start) => shift + (slack - added * opened) / starts.length + (start ? added : 0));
                        },
                    });
                    return {
                        left,
                        lines: Array.zipWith(lines, shifts, ({ slot, baseline }, shift) => {
                            const top = box.y + baseline + shift - slot.line.ascent;
                            const strip = Region.of(Path.fromShape(Path.Shape.cases.Rect.make({ x: left, y: top, width, height: slot.line.ascent + slot.line.descent })));
                            const blocked = Array.sortWith(
                                setting.exclusions.flatMap((exclusion) => Option.toArray(exclusion.combine(strip, 'intersection').bounds())),
                                Struct.get('minX'),
                                Order.Number,
                            );
                            const [edge, gaps] = Array.mapAccum(blocked, left, (cursor, { minX, maxX }) => [Math.max(cursor, maxX), { left: cursor, width: minX - cursor }] as const);
                            return { slot, baseline: top + slot.line.ascent, band: Array.max(Array.append(gaps, { left: edge, width: left + width - edge }), Order.mapInput(Order.Number, Struct.get('width'))) };
                        }),
                    };
                }),
            };
        };
        const settle = (widths: Widths, seen: readonly Widths[]): ReturnType<typeof layout> => {
            const laid = layout(widths);
            const bands = new Map(laid.columns.flatMap(({ lines }) => lines.map(({ slot, band }) => [slot.line, band.width] as const)));
            const next = laid.composed.map((lines, at) => lines.map((line, index) => bands.get(line) ?? lineWidthAt(Array.getUnsafe(widths, at), index)));
            return [widths, ...seen].some((tried) => next.every((row, at) => row.every((value, index) => value === lineWidthAt(Array.getUnsafe(tried, at), index)))) ? laid : settle(next, [widths, ...seen]);
        };
        const { columns, height, overflow, verdicts } = settle(
            paragraphs.slice(from.paragraph).map(() => [width]),
            [],
        );
        return Frame.make({
            columns: Array.map(columns, ({ left, lines }) => ({
                box: Box.make({ x: left, y: box.y, width, height }),
                lines: lines.map(({ slot, baseline, band }) => ({ paragraph: slot.paragraph, index: slot.index, line: Line.make({ ...slot.line, offset: slot.line.offset + band.left - left }), baseline })),
            })),
            overflow,
            verdicts,
        });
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

const bottom = ({ slot, baseline }: Placed) => baseline + slot.line.descent;
const penalty = (paragraphs: Array.NonEmptyReadonlyArray<Paragraph>, { paragraph, index, lines }: Slot) => {
    const kept = Option.match(Array.get(paragraphs, paragraph - 1), { onNone: () => 0, onSome: ({ style }) => style.keep.next });
    const within = Match.valueTags(Array.getUnsafe(paragraphs, paragraph).style.keep.lines, {
        Free: () => Option.none<typeof Reason.Type>(),
        Together: () => Option.some(Reason.cases.Kept.make({})),
        Ends: ({ start, end }) => Option.firstSomeOf([Option.liftPredicate(Reason.cases.Orphan.make({}), () => index < start), Option.liftPredicate(Reason.cases.Widow.make({}), () => lines - index < end)]),
    });
    return index < kept ? Option.some(Reason.cases.Kept.make({})) : Option.filter(within, () => index > 0);
};
const lowest = (low: number, high: number, holds: (height: number) => Option.Option<number>): number => {
    const middle = (low + high) / 2;
    return middle === low || middle === high ? high : Option.match(holds(middle), { onNone: () => lowest(middle, high, holds), onSome: (used) => lowest(Math.min(low, used), used, holds) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
