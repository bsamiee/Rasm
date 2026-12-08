import type { Path } from '@rasm/vector/path';
import { Array, Data, Number, Option, Order, Record, Result, Struct } from 'effect';
import type { Face } from '#/font/face';
import { Outline } from '#/shaping/outline';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Point = readonly [x: number, y: number];
type Side = 'left' | 'right';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN: Point = [0, 0];
const SIDE_SIGN = { left: 1, right: -1 } as const satisfies Record<Side, number>;
const FOLLOWING_RISE = { left: { lifted: 1, raised: 0 }, right: { lifted: 0, raised: 1 } } as const satisfies Record<Side, { readonly lifted: number; readonly raised: number }>;
const BAND_BOUNDS = Struct.makeReducer({ left: Number.ReducerMin, right: Number.ReducerMax });
const RINGS = new WeakMap<Path, Map<number, ReturnType<Path['toPolygons']>>>();

// --- [MODELS] --------------------------------------------------------------------------

class Profile extends Data.Class<{ readonly left: ReadonlyMap<number, number>; readonly right: ReadonlyMap<number, number>; readonly advance: number; readonly bandsPerEm: number }> {
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm' | 'metrics'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const slant = Math.tan((face.metrics.italicAngle * Math.PI) / 180);
        const [, segments] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, placed) => {
            const outline = Outline.glyph(face, placed.glyph);
            return [
                [pen[0] + placed.xAdvance, pen[1] + placed.yAdvance] as const,
                RINGS.getOrInsertComputed(outline, () => new Map())
                    .getOrInsertComputed(bandsPerEm, () =>
                        outline
                            .flatten(1 / bandsPerEm)
                            .toPolygons()
                            .filter(Array.isArrayNonEmpty)
                            .map((ring) => Array.dedupeAdjacent([...ring, Array.headNonEmpty(ring)])),
                    )
                    .flatMap((ring) =>
                        Array.window(
                            ring.map(({ x, y }): Point => [(x * placed.scale + y * slant + (pen[0] + placed.xOffset) / shaped.size) * scale, (y + (pen[1] + placed.yOffset) / shaped.size) * scale * bandsPerEm]),
                            2,
                        ),
                    ),
            ] as const;
        });
        const hits = segments.flat().flatMap(([from, to]) => {
            const [low, high] = [Math.min(from[1], to[1]), Math.max(from[1], to[1])];
            const at = (y: number) => from[0] + ((to[0] - from[0]) * (y - from[1])) / (to[1] - from[1]);
            return low === high ? [crossing(Math.floor(low), from[0], to[0])] : Array.range(Math.floor(low), Math.ceil(high) - 1).map((band) => crossing(band, at(Math.max(low, band)), at(Math.min(high, band + 1))));
        });
        const reduced = [...Map.groupBy(hits, Struct.get('band')).entries()].map(([band, rows]) => [band, BAND_BOUNDS.combineAll(rows)] as const);
        return new Profile({ left: new Map(reduced.map(([band, { left }]) => [band, left])), right: new Map(reduced.map(([band, { right }]) => [band, right])), advance: (shaped.advance() / shaped.size) * scale, bandsPerEm });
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
