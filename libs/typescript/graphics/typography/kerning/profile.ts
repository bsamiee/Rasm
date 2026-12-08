import { Array, Data, Function, flow, Number, Option, Order, Record, Result, Struct } from 'effect';
import { evaluate, getBoundingHull, getBounds, splitByDeviationFromStraightLine } from 'flo-bezier3';
import type { Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Point = readonly [x: number, y: number];
type Side = 'left' | 'right';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN: Point = [0, 0];
const SIDE_SIGN = { left: 1, right: -1 } as const satisfies Record<Side, number>;
const FOLLOWING_RISE = { left: { lifted: 1, raised: 0 }, right: { lifted: 0, raised: 1 } } as const satisfies Record<Side, { readonly lifted: number; readonly raised: number }>;
const BAND_BOUNDS = Struct.makeReducer({ left: Number.ReducerMin, right: Number.ReducerMax });
const OUTLINES = new WeakMap<Font, Map<number, readonly (readonly Point[])[]>>();

// --- [MODELS] --------------------------------------------------------------------------

class Profile extends Data.Class<{ readonly left: ReadonlyMap<number, number>; readonly right: ReadonlyMap<number, number>; readonly advance: number; readonly bandsPerEm: number }> {
    static readonly traceOutline = (font: Font, glyph: number): readonly (readonly Point[])[] =>
        OUTLINES.getOrInsertComputed(font, () => new Map()).getOrInsertComputed(glyph, () =>
            Array.match(font.glyphToJson(glyph), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((next) => next.type !== 'M') })
                .map((commands) => {
                    const [x = 0, y = 0] = Array.headNonEmpty(commands).values;
                    const start: Point = [x, y];
                    const [, traced] = Array.mapAccum(commands, start, (cursor, { values }) => {
                        const controls = Array.chunksOf(values, 2).map(([cx, cy = 0]): Point => [cx, cy]);
                        const curve = [cursor, ...controls].map(([cx, cy]) => [cx, cy]);
                        const reached =
                            controls.length < 2
                                ? Array.match(controls, { onEmpty: () => [start], onNonEmpty: Function.identity })
                                : ((getBoundingHull(curve, false)?.length ?? 0) > 2
                                      ? splitByDeviationFromStraightLine(curve, 0.5).slice(1)
                                      : [
                                            ...getBounds(curve)
                                                .ts.flat()
                                                .filter((t) => t > 0 && t < 1)
                                                .toSorted(Order.Number),
                                            1,
                                        ]
                                  ).map(flow(evaluate(curve), ([cx = 0, cy = 0]): Point => [cx, cy]));
                        return [Option.getOrElse(Array.last(reached), () => cursor), reached] as const;
                    });
                    return Array.dedupeAdjacentWith(traced.flat(), (left, right) => left[0] === right[0] && left[1] === right[1]);
                })
                .filter((contour) => contour.length >= 2),
        );
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm' | 'metrics'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const slant = Math.tan((face.metrics.italicAngle * Math.PI) / 180);
        const [, segments] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, placed) => [
            [pen[0] + placed.xAdvance, pen[1] + placed.yAdvance] as const,
            Profile.traceOutline(face.font, placed.glyph).flatMap((contour) =>
                Array.window(
                    contour.map(([x, y]): Point => [((x * placed.scale + y * slant) / face.unitsPerEm + pen[0] + placed.xOffset) * scale, (y / face.unitsPerEm + pen[1] + placed.yOffset) * scale * bandsPerEm]),
                    2,
                ),
            ),
        ]);
        const hits = segments.flat().flatMap(([from, to]) => {
            const [low, high] = [Math.min(from[1], to[1]), Math.max(from[1], to[1])];
            const at = (y: number) => from[0] + ((to[0] - from[0]) * (y - from[1])) / (to[1] - from[1]);
            return low === high ? [crossing(Math.floor(low), from[0], to[0])] : Array.range(Math.floor(low), Math.ceil(high) - 1).map((band) => crossing(band, at(Math.max(low, band)), at(Math.min(high, band + 1))));
        });
        const reduced = [...Map.groupBy(hits, Struct.get('band')).entries()].map(([band, rows]) => [band, BAND_BOUNDS.combineAll(rows)] as const);
        return new Profile({ left: new Map(reduced.map(([band, { left }]) => [band, left])), right: new Map(reduced.map(([band, { right }]) => [band, right])), advance: shaped.advance() * scale, bandsPerEm });
    };
    static readonly measureGaps = (left: Profile, right: Profile, { following, rise }: { readonly following: Side; readonly rise: number }): ReadonlyMap<number, number> => {
        const { lifted, raised } = Record.map(FOLLOWING_RISE[following], Number.multiply(rise));
        return new Map(Array.filterMap(left.right, ([band, edge]) => Option.match(Option.fromUndefinedOr(right.left.get(band + lifted - raised)), { onNone: () => Result.failVoid, onSome: (facing) => Result.succeed([band + lifted, left.advance + facing - edge] as const) })));
    };

    bound(side: Side, { slant, top, foot }: { readonly slant: number; readonly top: number; readonly foot: number }) {
        const sign = SIDE_SIGN[side];
        const [low, high] = [foot * this.bandsPerEm, top * this.bandsPerEm];
        const [first, last] = [Math.ceil(low), Math.ceil(high) - 1];
        const line = first <= last ? Array.range(first, last).map((band) => [band, (sign * slant * (band - low)) / (high - low)] as const) : [];
        const edge = this[side];
        const touching = Array.filterMap(line, ([band, x]) => Option.match(Option.fromUndefinedOr(edge.get(band)), { onNone: () => Result.failVoid, onSome: (inked) => Result.succeed(sign * (inked - x)) }));
        return Array.match(touching, { onEmpty: () => this, onNonEmpty: (nonEmpty) => new Profile({ ...this, [side]: new Map([...edge, ...line.map(([band, x]) => [band, sign * Array.min(nonEmpty, Order.Number) + x] as const)]) }) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const crossing = (band: number, entry: number, exit: number) => ({ band, left: Math.min(entry, exit), right: Math.max(entry, exit) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
