import { Array, Data, Function, Option, Order, Predicate, Struct } from 'effect';
import { Script } from 'icu';
import { Line } from '#/composition/line';
import { Paragraph } from '#/composition/paragraph';
import { ShapedText } from '#/shaping/shaped-text';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Align = keyof typeof ALIGNS;
type Merge = 'separate' | 'merge' | 'auto';
type Level = { readonly annotations: Array.NonEmptyReadonlyArray<Paragraph>; readonly align: Align } & ({ readonly position: keyof typeof SIDES; readonly merge: Merge } | { readonly position: 'inter-character' });
type Laid = { readonly paragraph: Paragraph; readonly line: Line };

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOPOMOFO = Script.Bopomofo.shortName();
const UNHUNG = /[\p{Cc}\p{Zl}\p{Zp}\u{FFFC}]/u;
const SIDES = {
    over: { sign: 1, near: 'descent', far: 'ascent', opposite: 'under' },
    under: { sign: -1, near: 'ascent', far: 'descent', opposite: 'over' },
} as const;
const ALIGNS = {
    start: { hangs: { start: false, end: true }, place: () => ({ lead: 0, gap: 0 }) },
    center: { hangs: { start: true, end: true }, place: (extra) => ({ lead: extra / 2, gap: 0 }) },
    'space-between': { hangs: { start: false, end: false }, place: (extra, gaps) => (gaps > 0 ? { lead: 0, gap: extra / gaps } : { lead: extra / 2, gap: 0 }) },
    'space-around': {
        hangs: { start: true, end: true },
        place: (extra, gaps, cap) => {
            const inset = Math.min(extra / (gaps + 1), cap);
            return gaps > 0 ? { lead: inset / 2, gap: (extra - inset) / gaps } : { lead: extra / 2, gap: 0 };
        },
    },
} as const satisfies Record<string, { readonly hangs: Record<'start' | 'end', boolean>; readonly place: (extra: number, gaps: number, cap: number) => { readonly lead: number; readonly gap: number } }>;

// --- [MODELS] --------------------------------------------------------------------------

class Ruby extends Data.Class<{ readonly bases: Array.NonEmptyReadonlyArray<Paragraph>; readonly levels: Array.NonEmptyReadonlyArray<Level>; readonly align: Align }> {
    static readonly of = (bases: Array.NonEmptyReadonlyArray<Paragraph>, levels: Array.NonEmptyReadonlyArray<Pick<Level, 'annotations'> & { readonly position?: Level['position'] | 'alternate'; readonly merge?: Merge; readonly align?: Align }>, align: Align = 'space-around') =>
        new Ruby({
            bases,
            align,
            levels: Array.mapAccum(levels, Option.none<keyof typeof SIDES>(), (previous, { annotations, position = 'alternate', merge = 'separate', align: own = align }): readonly [Option.Option<keyof typeof SIDES>, Level] => {
                const side = position === 'alternate' ? Option.match(previous, { onNone: () => 'over' as const, onSome: (last) => SIDES[last].opposite }) : position;
                return side === 'inter-character' ? [previous, { annotations, align: own, position: side }] : [Option.some(side), { annotations, align: own, position: side, merge }];
            })[1],
        });

    inline(source: string, at: number) {
        const { bases, levels, align } = this;
        const direction = Array.headNonEmpty(bases).bidi.base();
        const count = Math.max(bases.length, ...levels.map(({ annotations }) => annotations.length));
        const order = Array.makeBy(count, Function.identity);
        const [visual] = Direction.toVisual(direction, order, Array.reverse(order));
        const based = Array.makeBy(count, (column) => Option.map(Array.get(bases, column), laid));
        const interlinear = levels
            .filter((level) => level.position !== 'inter-character')
            .map((level) => {
                const pieces = Array.map(level.annotations, laid);
                return { ...level, pieces, cap: 2 * Array.max(Array.map(level.annotations, sized), Order.Number), merged: (pieces.length === 1 && count > 1) || level.merge === 'merge' || (level.merge === 'auto' && pieces.some(({ line }, column) => line.advance() > advance(Array.getUnsafe(based, column)))) };
            });
        const uprights = levels
            .filter((level) => level.position === 'inter-character')
            .flatMap(({ annotations, align: own }) => annotations.map((paragraph, index) => ({ ...laid(paragraph), align: own, width: sized(paragraph), column: annotations.length === 1 && count > 1 ? Array.lastNonEmpty(visual) : index })))
            .map(({ paragraph, line, ...upright }) => {
                const [height, stack] = Array.mapAccum(line.runs, 0, (depth, run) => {
                    const turned = Line.Run.match(run, {
                        Inline: (inline) => inline,
                        Shaped: (held) => ({
                            ...held,
                            shaped: Option.match(
                                Array.findFirst(paragraph.items.filter(Paragraph.Item.$is('Text')), ({ span }) => span.contains(held.shaped.span.start)),
                                {
                                    onNone: () => held.shaped,
                                    onSome: ({ shaping }) => ShapedText.of(shaping.font, { ...shaping.run, item: Option.some(held.shaped.span), vertical: true }, shaping.style),
                                },
                            ),
                        }),
                    });
                    return [depth + Line.Run.match(turned, { Shaped: ({ shaped }) => shaped.advance(), Inline: ({ ascent, descent }) => ascent + descent }), { run: turned, depth }] as const;
                });
                return { ...upright, height, stack };
            });
        const gutters = Array.makeBy(count, (column) => Math.sumPrecise(uprights.filter((upright) => upright.column === column).map(Struct.get('width'))));
        const spanned = (widths: readonly number[]) => Math.sumPrecise([...widths, ...gutters]) - Array.getUnsafe(gutters, Array.lastNonEmpty(visual));
        const widths = interlinear.filter(Struct.get('merged')).reduce(
            (held, { pieces }) => {
                const deficit = Math.sumPrecise(pieces.map(({ line }) => line.advance())) - spanned(held);
                return deficit > 0 ? Array.map(held, (column) => column + deficit / count) : held;
            },
            Array.makeBy(count, (column) => Math.max(advance(Array.getUnsafe(based, column)), ...interlinear.filter(({ merged }) => !merged).map(({ pieces }) => advance(Array.get(pieces, column))))),
        );
        const lefts = Array.makeBy(count, (column) => Math.sumPrecise(visual.slice(0, visual.indexOf(column)).map((prior) => Array.getUnsafe(widths, prior) + Array.getUnsafe(gutters, prior))));
        const settled = Array.map(based, (held, column) => Option.map(held, (base) => distribute([base], { width: Array.getUnsafe(widths, column), align, cap: Infinity })));
        const bodies = Array.map(based, (held) => content(Option.toArray(held).map(Struct.get('line'))));
        const beside = Array.map(uprights, ({ column, align: own, height, width, ...upright }, index) => {
            const body = Array.getUnsafe(bodies, column);
            const offset = Math.sumPrecise(
                uprights
                    .slice(0, index)
                    .filter((prior) => prior.column === column)
                    .map(Struct.get('width')),
            );
            return { ...upright, x: Array.getUnsafe(lefts, column) + Array.getUnsafe(widths, column) + offset + width / 2, y: own === 'start' ? body.ascent : (body.ascent - body.descent + height) / 2, height };
        });
        const [reach, stacked] = Array.mapAccum(interlinear, { over: Math.max(...bodies.map(Struct.get('ascent')), ...beside.map(Struct.get('y'))), under: Math.max(...bodies.map(Struct.get('descent')), ...beside.map(({ y, height }) => height - y)) }, (held, level) => {
            const metrics = content(level.pieces.map(Struct.get('line')));
            const { sign, near, far } = SIDES[level.position];
            const boxes = level.merged
                ? [{ x: 0, box: distribute(level.pieces, { width: spanned(widths), align: level.align, cap: level.cap }) }]
                : level.pieces.map((piece, column) => ({ x: Array.getUnsafe(lefts, column), box: distribute([piece], { width: Array.getUnsafe(widths, column), align: level.align, cap: level.cap }) }));
            return [{ ...held, [level.position]: held[level.position] + metrics[near] + metrics[far] }, boxes.flatMap(({ x, box }) => box.placed.map((piece) => ({ ...piece, x: x + piece.x, y: sign * (held[level.position] + metrics[near]) })))] as const;
        });
        const inset = (column: number, side: 'left' | 'right') => Option.match(Array.getUnsafe(settled, column), { onNone: () => Array.getUnsafe(widths, column), onSome: (box) => box[side] });
        const [start, end] = Direction.toVisual(direction, inset(Array.headNonEmpty(visual), 'left'), Array.getUnsafe(gutters, Array.lastNonEmpty(visual)) > 0 ? 0 : inset(Array.lastNonEmpty(visual), 'right'));
        const half = Math.max(0, ...interlinear.flatMap(({ annotations }) => annotations.map(sized))) / 2;
        const hung = (offset: number, hang: number, allowed: boolean) => (allowed && Option.exists(Option.fromUndefinedOr(source.codePointAt(offset)), (point) => !UNHUNG.test(String.fromCodePoint(point))) ? Math.min(hang, half) : 0);
        const [left, right] = Direction.toVisual(direction, hung(at - 1, start, ALIGNS[align].hangs.start), hung(at + 1, end, ALIGNS[align].hangs.end));
        return Object.assign(
            Paragraph.Styled.Inline({
                span: Span.make({ start: at, end: at + 1 }),
                width: Math.sumPrecise([...widths, ...gutters]) - left - right,
                ascent: Math.max(reach.over, ...Array.getSomes(based).map(({ line }) => line.ascent)),
                descent: Math.max(reach.under, ...Array.getSomes(based).map(({ line }) => line.descent)),
            }),
            {
                runs: [
                    ...[...settled.flatMap((held, column) => Option.toArray(held).flatMap(({ placed }) => placed.map((piece) => ({ ...piece, x: Array.getUnsafe(lefts, column) + piece.x, y: 0 })))), ...stacked.flat()].flatMap(({ line, x, y }) =>
                        line.placed().map((placed) => ({ run: placed.run, x: x + placed.left - left, y })),
                    ),
                    ...beside.flatMap(({ stack, x, y }) => stack.map(({ run, depth }) => ({ run, x: x - left, y: y - depth }))),
                ],
            },
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const laid = (paragraph: Paragraph): Laid => ({ paragraph, line: Array.headNonEmpty(paragraph.compose(paragraph.measure(Infinity).width)) });
const sized = ({ items }: Paragraph) => Option.match(Array.findFirst(items, Paragraph.Item.$is('Text')), { onNone: () => 0, onSome: ({ shaping }) => shaping.style.size });
const advance = (held: Option.Option<Laid>) => Option.match(held, { onNone: () => 0, onSome: ({ line }) => line.advance() });
const content = (lines: readonly Line[]) => {
    const areas = lines.flatMap((line) =>
        line.runs.map(
            Line.Run.match({
                Inline: Struct.pick(['ascent', 'descent']),
                Shaped: ({ face, font, shaped }) => {
                    const { ascender, descender } = face.metrics.at(font).extents.horizontal;
                    return { ascent: ascender * shaped.size, descent: -descender * shaped.size };
                },
            }),
        ),
    );
    return { ascent: Math.max(0, ...areas.map(Struct.get('ascent'))), descent: Math.max(0, ...areas.map(Struct.get('descent'))) };
};
const distribute = (pieces: Array.NonEmptyReadonlyArray<Laid>, { width, align, cap }: { readonly width: number; readonly align: Align; readonly cap: number }) => {
    const direction = Array.headNonEmpty(pieces).paragraph.bidi.base();
    const graphed = Array.map(pieces, ({ paragraph: { text }, line }) => {
        const blocks = ScriptRun.of(text)
            .filter(({ spacing, code }) => spacing === 'block' && code !== BOPOMOFO)
            .map(Struct.get('span'));
        return { line, graphemes: Span.graphemes(text).map(({ start }) => ({ start, block: blocks.some((block) => block.contains(start)) })) };
    });
    const joints = Array.window(graphed, 2).map(([before, after]) => Option.exists(Array.last(before.graphemes), Struct.get('block')) && Option.exists(Array.head(after.graphemes), Struct.get('block')));
    const inner = Array.map(graphed, ({ graphemes }) =>
        Array.window(graphemes, 2)
            .filter((pair) => pair.every(Struct.get('block')))
            .map(([, after]) => after.start),
    );
    const gaps = inner.flat().length + joints.filter(Function.identity).length;
    const extra = width - Math.sumPrecise(pieces.map(({ line }) => line.advance()));
    const { lead, gap } = ALIGNS[align].place(extra, gaps, cap);
    const widened = Array.zipWith(pieces, inner, ({ line }, boundaries) =>
        Line.make({
            ...line,
            runs: Array.map(
                line.runs,
                Line.Run.match({
                    Inline: (inline) => inline,
                    Shaped: (held) => {
                        const { glyphs, span } = held.shaped;
                        const backward = held.level % 2 === 1;
                        const order = glyphs.map(({ cluster }, index) => [cluster, index] as const);
                        const carriers = new Map(backward ? order.toReversed() : order);
                        const ends = new Map(Array.window([...Array.dedupe(glyphs.map(Struct.get('cluster')).toSorted(Order.Number)), span.end], 2).map(([own, next]) => [next, carriers.get(own)] as const));
                        const taken = new Set(boundaries.map((boundary) => ends.get(boundary)).filter(Predicate.isNotUndefined));
                        return { ...held, shaped: ShapedText.make({ ...held.shaped, glyphs: glyphs.map((glyph, index) => (taken.has(index) ? { ...glyph, xAdvance: glyph.xAdvance + gap, xOffset: glyph.xOffset + (backward ? gap : 0) } : glyph)) }) };
                    },
                }),
            ),
        }),
    );
    const [, starts] = Array.mapAccum(widened, lead, (offset, line, index) => [offset + line.advance() + (joints[index] === true ? gap : 0), offset] as const);
    const [left, right] = Direction.toVisual(direction, lead, extra - lead - gap * gaps);
    return { left, right, placed: Array.zipWith(widened, starts, (line, start) => ({ line, x: Direction.toVisual(direction, start, width - start - line.advance())[0] })) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ruby };
