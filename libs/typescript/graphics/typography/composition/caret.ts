import { Array, Data, Option, Order, Struct } from 'effect';
import { Line } from '#/composition/line';
import type { Paragraph } from '#/composition/paragraph';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Position = { readonly offset: number; readonly x: number; readonly level: number };

// --- [MODELS] --------------------------------------------------------------------------

class Caret extends Data.Class<{ readonly positions: Array.NonEmptyReadonlyArray<Position> }> {
    static readonly of = ({ source, text, offset }: Pick<Paragraph, 'source' | 'text' | 'offset'>, line: Line) =>
        new Caret({
            positions: Array.dedupeWith(
                Array.flatMap(
                    Array.sortWith(line.placed(), ({ run }) => line.runs.indexOf(run), Order.Number),
                    ({ run, left }): Array.NonEmptyReadonlyArray<Position> => {
                        const direction = Direction.ofLevel(run.level);
                        const inner = Span.graphemes(source, run.span).slice(0, -1).map(Struct.get('end'));
                        const { edges, xs } = Line.Run.match(run, {
                            Shaped: ({ shaped, face, font, span }) => {
                                const box = { left, right: left + shaped.advance() };
                                const [, placed] = Array.mapAccum(shaped.glyphs, left, (pen, glyph) => [pen + glyph.xAdvance, { ...glyph, pen }] as const);
                                const cells = Array.sortWith(Array.match(placed, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((one, other) => one.cluster === other.cluster) }), (cell) => Array.headNonEmpty(cell).cluster, Order.Number);
                                const stops = Array.zipWith(cells, [...cells.slice(1).map((cell) => Array.headNonEmpty(cell).cluster), shaped.span.end], (cell, end) => {
                                    const bounds = { left: Array.headNonEmpty(cell).pen, right: Array.lastNonEmpty(cell).pen + Array.lastNonEmpty(cell).xAdvance };
                                    const [first, last] = [bounds[Direction.toPhysical(direction, 'start')], bounds[Direction.toPhysical(direction, 'end')]];
                                    const graphemes = Span.graphemes(shaped.text, Span.make({ start: Array.headNonEmpty(cell).cluster, end }));
                                    const carets =
                                        graphemes.length > 1
                                            ? Array.findFirst(cell, (glyph) =>
                                                  Option.liftPredicate(
                                                      Array.sortWith(
                                                          face.layout.ligatureCarets(font, glyph.glyph).map((caret) => glyph.pen + glyph.xOffset + caret * shaped.size * glyph.scale),
                                                          (caret) => Math.abs(caret - first),
                                                          Order.Number,
                                                      ),
                                                      (held) => held.length === graphemes.length - 1,
                                                  ),
                                              )
                                            : Option.none();
                                    return graphemes.map(({ start }, index) => ({
                                        start,
                                        x: carets.pipe(
                                            Option.flatMap(Array.get(index - 1)),
                                            Option.getOrElse(() => first + ((last - first) * index) / graphemes.length),
                                        ),
                                    }));
                                }).flat();
                                const from = offset(span.start);
                                const [rest, aligned] = Array.mapAccum(text.slice(from, offset(span.end)).split(''), shaped.span.start, (scan, unit) => {
                                    const found = shaped.text.indexOf(unit, scan);
                                    return [found + 1, found] as const;
                                });
                                return {
                                    edges: box,
                                    xs: inner.map((boundary) =>
                                        Array.get(aligned, offset(boundary) - from).pipe(
                                            Option.getOrElse(() => rest),
                                            (at) => Array.findLast(stops, ({ start }) => start <= at),
                                            Option.match({ onNone: () => box[Direction.toPhysical(direction, 'start')], onSome: Struct.get('x') }),
                                        ),
                                    ),
                                };
                            },
                            Inline: ({ width }) => ({ edges: { left, right: left + width }, xs: [] }),
                        });
                        return [{ offset: run.span.start, x: edges[Direction.toPhysical(direction, 'start')], level: run.level }, ...Array.zipWith(inner, xs, (at, x) => ({ offset: at, x, level: run.level })), { offset: run.span.end, x: edges[Direction.toPhysical(direction, 'end')], level: run.level }];
                    },
                ),
                (before, after) => before.offset === after.offset && before.level === after.level,
            ),
        });

    readonly #graphemes = Array.window(this.positions, 2).filter(([before, after]) => before.offset < after.offset);

    hit(x: number): { readonly offset: number; readonly affinity: 'before' | 'after' } {
        return Array.match(this.#graphemes, {
            onEmpty: () => ({ offset: Array.headNonEmpty(this.positions).offset, affinity: 'after' }),
            onNonEmpty: (graphemes) => {
                const [before, after] = Array.min(
                    graphemes,
                    Order.mapInput(Order.Number, ([start, end]: readonly [Position, Position]) => Math.max(Math.min(start.x, end.x) - x, 0, x - Math.max(start.x, end.x))),
                );
                return Math.abs(x - before.x) <= Math.abs(x - after.x) ? { offset: before.offset, affinity: 'after' } : { offset: after.offset, affinity: 'before' };
            },
        });
    }
    selection(span: Span): readonly { readonly start: number; readonly end: number }[] {
        return Array.match(
            Array.sortWith(
                this.#graphemes.map(([before, after]) => ({ start: Math.min(before.x, after.x), end: Math.max(before.x, after.x), selected: span.overlaps(Span.make({ start: before.offset, end: after.offset })) })).filter(({ start, end }) => start < end),
                Struct.get('start'),
                Order.Number,
            ),
            {
                onEmpty: Array.empty,
                onNonEmpty: (visual) =>
                    Array.groupWith(visual, (one, other) => one.selected === other.selected)
                        .filter((group) => Array.headNonEmpty(group).selected)
                        .map((group) => ({ start: Array.headNonEmpty(group).start, end: Array.lastNonEmpty(group).end })),
            },
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Caret };
