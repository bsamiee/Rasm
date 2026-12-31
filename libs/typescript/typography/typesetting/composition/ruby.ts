import { Script } from '@rasm/icu/icu4x';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Data, Function, Number, Option, type Record, Struct } from 'effect';
import { Line } from '#/composition/line';
import { Drawing } from '#/drawing';
import type { Paragraph } from '#/paragraph';
import type { BidiLevels } from '#/text/bidi-levels';
import { TextDirection } from '#/text/direction';
import { ScriptRun } from '#/text/script-run';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const BOPOMOFO = Script.Bopomofo.shortName();
const SIDES = { over: { sign: 1, near: 'descent', far: 'ascent', opposite: 'under' }, under: { sign: -1, near: 'ascent', far: 'descent', opposite: 'over' } } as const;
const UNHUNG = /[\p{Cc}\p{Zl}\p{Zp}\u{FFFC}]/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Align = keyof typeof ALIGNS;
type Merge = 'separate' | 'merge' | 'auto';
type Level = { readonly annotations: Array.NonEmptyReadonlyArray<Paragraph>; readonly align: Align } & ({ readonly position: keyof typeof SIDES; readonly merge: Merge } | { readonly position: 'inter-character' });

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

    inline(context: BidiLevels, baseOffset: number) {
        const { bases, levels, align } = this;
        const direction = context.directionAt(baseOffset);
        const count = levels.reduce((widest, { annotations }) => Math.max(widest, annotations.length), bases.length);
        const order = Array.makeBy(count, Function.identity);
        const visual = TextDirection.reorder(direction, order);
        const based = Array.makeBy(count, (column) => Option.map(Array.get(bases, column), single));
        const interlinear = levels
            .filter((level) => level.position !== 'inter-character')
            .map((level) => {
                const pieces = Array.map(level.annotations, single);
                return { ...level, pieces, size: Number.ReducerMax.combineAll(pieces.map(sized)), merged: (pieces.length === 1 && count > 1) || level.merge === 'merge' || (level.merge === 'auto' && pieces.some((line, column) => line.advance() > advance(Array.getUnsafe(based, column)))) };
            });
        const interCharacter = levels
            .filter((level) => level.position === 'inter-character')
            .flatMap(({ annotations, align: own }) =>
                annotations.map((paragraph, index) => {
                    const line = single(paragraph);
                    const upright = Line.Run.$match({
                        Shaped: ({ shaped }) => {
                            const uprightShape = shaped.reshape({ vertical: true });
                            return { length: uprightShape.advance(), drawing: uprightShape.drawing };
                        },
                        Inline: ({ box: { ascent, descent, drawing = Drawing.empty } }) => ({ length: ascent + descent, drawing }),
                    });
                    const [height, stack] = Array.mapAccum(line.runs, 0, (depth, run) => {
                        const { length, drawing } = upright(run);
                        return [depth + length, { drawing, depth }] as const;
                    });
                    return { align: own, width: sized(line), column: annotations.length === 1 && count > 1 ? Array.lastNonEmpty(visual) : index, height, stack };
                }),
            );
        const byColumn = Map.groupBy(interCharacter, Struct.get('column'));
        const interCharacterWidths = Array.makeBy(count, (column) => Math.sumPrecise((byColumn.get(column) ?? []).values().map(Struct.get('width'))));
        const spanned = (widths: readonly number[]) => Math.sumPrecise(widths) + Math.sumPrecise(interCharacterWidths) - Array.getUnsafe(interCharacterWidths, Array.lastNonEmpty(visual));
        const merged = interlinear.filter((level) => level.merged);
        const separate = interlinear.filter((level) => !level.merged);
        const widths = merged.reduce(
            (columnWidths, { pieces }) => {
                const deficit = Math.sumPrecise(pieces.map((line) => line.advance())) - spanned(columnWidths);
                return deficit > 0 ? Array.map(columnWidths, (column) => column + deficit / count) : columnWidths;
            },
            Array.makeBy(count, (column) => separate.reduce((width, { pieces }) => Math.max(width, advance(Array.get(pieces, column))), advance(Array.getUnsafe(based, column)))),
        );
        const lefts = Array.makeBy(count, (column) => Math.sumPrecise(visual.slice(0, visual.indexOf(column)).map((prior) => Array.getUnsafe(widths, prior) + Array.getUnsafe(interCharacterWidths, prior))));
        const baseBoxes = Array.map(based, (line, column) => Option.map(line, (base) => distribute([base], { width: Array.getUnsafe(widths, column), align, cap: Infinity })));
        const bodies = Array.map(based, (line) => line.pipe(Option.toArray, content));
        const interCharacterBoxes = Array.map(interCharacter, ({ column, align: own, height, width, ...upright }, index) => {
            const body = Array.getUnsafe(bodies, column);
            const offset = Math.sumPrecise(
                interCharacter
                    .slice(0, index)
                    .filter((prior) => prior.column === column)
                    .map(Struct.get('width')),
            );
            return { ...upright, x: Array.getUnsafe(lefts, column) + Array.getUnsafe(widths, column) + offset + width / 2, y: own === 'start' ? body.ascent : (body.ascent - body.descent + height) / 2, height };
        });
        const edges = bodies.reduce(({ over, under }, { ascent, descent }) => ({ over: Math.max(over, ascent), under: Math.max(under, descent) }), { over: -Infinity, under: -Infinity });
        const [reach, stacked] = Array.mapAccum(
            interlinear,
            interCharacterBoxes.reduce(({ over, under }, { y, height }) => ({ over: Math.max(over, y), under: Math.max(under, height - y) }), edges),
            (extents, level) => {
                const metrics = content(level.pieces);
                const { sign, near, far } = SIDES[level.position];
                const boxes = level.merged
                    ? [{ x: 0, box: distribute(level.pieces, { width: spanned(widths), align: level.align, cap: 2 * level.size }) }]
                    : level.pieces.map((piece, column) => ({ x: Array.getUnsafe(lefts, column), box: distribute([piece], { width: Array.getUnsafe(widths, column), align: level.align, cap: 2 * level.size }) }));
                return [{ ...extents, [level.position]: extents[level.position] + metrics[near] + metrics[far] }, boxes.flatMap(({ x, box }) => box.pieces.map((piece) => ({ ...piece, x: x + piece.x, y: sign * (extents[level.position] + metrics[near]) })))] as const;
            },
        );
        const inset = (column: number, side: 'left' | 'right') => Option.match(Array.getUnsafe(baseBoxes, column), { onNone: () => Array.getUnsafe(widths, column), onSome: (box) => box[side] });
        const [start, end] = TextDirection.toVisual(direction, inset(Array.headNonEmpty(visual), 'left'), Array.getUnsafe(interCharacterWidths, Array.lastNonEmpty(visual)) > 0 ? 0 : inset(Array.lastNonEmpty(visual), 'right'));
        const half = interlinear.reduce((size, level) => Math.max(size, level.size), 0) / 2;
        const hung = (offset: number, hang: number, allowed: boolean) => (allowed && Option.exists(Option.fromUndefinedOr(context.text.codePointAt(offset)), (point) => !UNHUNG.test(String.fromCodePoint(point))) ? Math.min(hang, half) : 0);
        const overhang = { start: hung(baseOffset - 1, start, ALIGNS[align].hangs.start), end: hung(baseOffset + 1, end, ALIGNS[align].hangs.end) };
        const [left, right] = TextDirection.toVisual(direction, overhang.start, overhang.end);
        const level = baseBoxes.flatMap((box, column) => Option.toArray(box).flatMap(({ pieces }) => pieces.map((piece) => ({ ...piece, x: Array.getUnsafe(lefts, column) + piece.x, y: 0 }))));
        return {
            width: Math.sumPrecise([...widths, ...interCharacterWidths]) - left - right,
            ...Line.tallest.combineAll([{ ascent: reach.over, descent: reach.under }, ...Array.getSomes(based)]),
            overhang,
            drawing: Drawing.concat(...[...level, ...stacked.flat()].map(({ line, x, y }) => line.drawing.place(Point.of(x - left, y))), ...interCharacterBoxes.flatMap(({ stack, x, y }) => stack.map(({ drawing, depth }) => drawing.place(Point.of(x - left, y - depth))))),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const advance = (base: Option.Option<Line>) => Option.match(base, { onNone: () => 0, onSome: (line) => line.advance() });
const single = (paragraph: Paragraph) => Array.headNonEmpty(paragraph.compose());
const sized = (line: Line) => line.runs.find(Line.Run.$is('Shaped'))?.shaped.size ?? 0;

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

const content = (lines: readonly Line[]) =>
    Line.tallest.combineAll([
        { ascent: 0, descent: 0 },
        ...lines.flatMap((line) =>
            line.runs.map(
                Line.Run.$match({
                    Inline: ({ box }) => ({ ascent: box.ascent, descent: box.descent }),
                    Shaped: ({ shaped: { font, size } }) => {
                        const { ascender, descender } = font.metrics.content();
                        return { ascent: ascender * size, descent: -descender * size };
                    },
                }),
            ),
        ),
    ]);

const distribute = (lines: Array.NonEmptyReadonlyArray<Line>, { width, align, cap }: { readonly width: number; readonly align: Align; readonly cap: number }) => {
    const { direction } = Array.headNonEmpty(lines);
    const graphed = Array.map(lines, ({ paragraph: { text } }) => {
        const blocks = Span.locate(ScriptRun.of(text).filter(({ spacing, code }) => spacing === 'block' && code !== BOPOMOFO));
        return Span.graphemes(text).map(({ start }) => ({ start, block: Option.isSome(blocks.at(start)) }));
    });
    const joints = Array.window(graphed, 2).map(([before, after]) => before.at(-1)?.block === true && after[0]?.block === true);
    const inner = Array.map(graphed, (graphemes) => Array.window(graphemes, 2).flatMap(([before, after]) => (before.block && after.block ? [after.start] : [])));
    const gaps = inner.flat().length + joints.filter(Function.identity).length;
    const extra = width - Math.sumPrecise(lines.map((line) => line.advance()));
    const { lead, gap } = ALIGNS[align].place(extra, gaps, cap);
    const widened = Array.zipWith(lines, inner, (line, boundaries) => new Line({ ...line, runs: Array.map(line.runs, (run) => (Line.Run.$is('Shaped')(run) ? { ...run, shaped: run.shaped.space(boundaries.map((boundary) => [boundary, gap] as const)) } : run)) }));
    const [, starts] = Array.mapAccum(widened, lead, (offset, line, index) => [offset + line.advance() + (joints[index] === true ? gap : 0), offset] as const);
    const [left, right] = TextDirection.toVisual(direction, lead, extra - lead - gap * gaps);
    return { left, right, pieces: Array.zipWith(widened, starts, (line, start) => ({ line, x: TextDirection.toVisual(direction, start, width - start - line.advance())[0] })) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ruby };
