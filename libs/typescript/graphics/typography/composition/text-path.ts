import type { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/measure';
import { Array, Function, Number, Option, Struct } from 'effect';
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
        const items = line.visual().flatMap(
            Line.Run.match({
                Shaped: ({ shaped, source }) => {
                    const graphemes = Span.graphemes(shaped.text, shaped.span);
                    return shaped.glyphs.map((glyph) => ({
                        source,
                        glyph: Option.some(glyph.glyph),
                        advance: glyph.xAdvance,
                        offset: Point.of(glyph.xOffset, glyph.yOffset),
                        scale: Point.of(shaped.size * glyph.scale, shaped.size),
                        character: graphemes.find((grapheme) => grapheme.contains(glyph.cluster)) ?? shaped.span,
                    }));
                },
                Inline: ({ source, width, span }) => [{ source, glyph: Option.none<number>(), advance: width, offset: Point.zero, scale: Point.of(1, 1), character: span }],
            }),
        );
        const characters = Array.match(items, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.character === right.character) });
        const [, placed] = Array.mapAccum(characters, start + line.offset, (pen, character) => {
            const advance = Math.sumPrecise(character.map(Struct.get('advance')));
            const mid = pen + advance / 2;
            const held = Option.flatMap(Option.liftPredicate(mid, Number.between({ minimum: 0, maximum: measure.length })), frame);
            return [
                pen + advance,
                Option.match(held, {
                    onNone: Array.empty,
                    onSome: (at) =>
                        Array.mapAccum(character, -advance / 2, (along, { source, glyph, offset, scale, ...item }) => {
                            const local = (point: Point) => Point.of(along + offset.x + point.x * scale.x, offset.y + point.y * scale.y);
                            return [
                                along + item.advance,
                                {
                                    source,
                                    glyph,
                                    transform: Transform.make({ a: at.unit.x * scale.x, b: at.unit.y * scale.x, c: at.normal.x * scale.y, d: at.normal.y * scale.y, ...Struct.renameKeys(place(at, local(Point.zero)), { x: 'e', y: 'f' }) }),
                                    warp: (point: Point) => {
                                        const moved = local(point);
                                        return Option.match(frame(mid + moved.x), { onNone: () => place(at, moved), onSome: (here) => place(here, Point.of(0, moved.y)) });
                                    },
                                },
                            ] as const;
                        })[1],
                }),
            ] as const;
        });
        return placed.flat();
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextPath };
