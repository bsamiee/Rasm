import type { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/measure';
import { Array, Function, Number, Option, pipe, Struct } from 'effect';
import { Line } from '#/composition/line';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDES = { left: Function.identity, right: (path: Path) => path.reversed() } as const satisfies Record<'left' | 'right', (path: Path) => Path>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const TextPath = {
    of: (line: Line, path: Path, { start = 0, side = 'left' }: { readonly start?: number; readonly side?: keyof typeof SIDES } = {}) => {
        const measure = PathMeasure.of(SIDES[side](path));
        const frame = (distance: number) => {
            const on = Number.clamp(distance, { minimum: 0, maximum: measure.length });
            return Option.flatMap(measure.at(on), ({ point, tangent }) => Option.map(tangent, (unit) => ({ origin: Point.add(point, Point.scale(unit, distance - on)), unit, normal: Point.of(unit.y, -unit.x) })));
        };
        const place = ({ origin, unit, normal }: Option.Option.Value<ReturnType<typeof frame>>, { x, y }: Point) => Point.add(origin, Point.add(Point.scale(unit, x), Point.scale(normal, y)));
        const [, items] = Array.mapAccum(
            pipe(
                line.visual(),
                Array.flatMap(
                    Line.Run.match({
                        Shaped: (run) => {
                            const graphemes = Span.graphemes(run.shaped.text, run.shaped.span);
                            return run.shaped.glyphs.map(({ glyph, cluster, xAdvance, xOffset, yOffset, scale }) => ({
                                placement: { ...run, glyph },
                                advance: xAdvance,
                                offset: Point.of(xOffset, yOffset),
                                scale: Point.of(run.shaped.size * scale, run.shaped.size),
                                character: graphemes.find((grapheme) => grapheme.contains(cluster)) ?? run.shaped.span,
                            }));
                        },
                        Inline: (run) => [{ placement: run, advance: run.width, offset: Point.zero, scale: Point.of(1, 1), character: run.span }],
                    }),
                ),
            ),
            start + line.offset,
            (pen, item) => [pen + item.advance, { ...item, pen }] as const,
        );
        return Array.match(items, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.character === right.character) }).flatMap((character) => {
            const mid = (Array.headNonEmpty(character).pen + Array.lastNonEmpty(character).pen + Array.lastNonEmpty(character).advance) / 2;
            return Option.liftPredicate(mid, Number.between({ minimum: 0, maximum: measure.length })).pipe(
                Option.flatMap(frame),
                Option.match({
                    onNone: Array.empty,
                    onSome: (at) =>
                        character.map(({ placement, pen, offset, scale }) => {
                            const local = (point: Point) => Point.of(pen - mid + offset.x + point.x * scale.x, offset.y + point.y * scale.y);
                            return {
                                ...placement,
                                transform: Transform.make({ a: at.unit.x * scale.x, b: at.unit.y * scale.x, c: at.normal.x * scale.y, d: at.normal.y * scale.y, ...Struct.renameKeys(place(at, local(Point.zero)), { x: 'e', y: 'f' }) }),
                                warp: (point: Point) => {
                                    const moved = local(point);
                                    return Option.match(frame(mid + moved.x), { onNone: () => place(at, moved), onSome: (here) => place(here, Point.of(0, moved.y)) });
                                },
                            };
                        }),
                }),
            );
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextPath };
