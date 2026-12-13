import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Data, Function, Number, Record, Result, Struct } from 'effect';
import { StyleTag } from 'harfbuzzjs/constants';
import type { Face } from '#/font/face';
import { Outline } from '#/shaping/outline';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Side = 'left' | 'right';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDES = { left: { extreme: Number.ReducerMin, inward: 1 }, right: { extreme: Number.ReducerMax, inward: -1 } } as const satisfies Record<Side, { readonly extreme: typeof Number.ReducerMin; readonly inward: number }>;
const FOLLOWING_RISE = { left: { lifted: 1, raised: 0 }, right: { lifted: 0, raised: 1 } } as const satisfies Record<Side, { readonly lifted: number; readonly raised: number }>;

// --- [MODELS] --------------------------------------------------------------------------

class Profile extends Data.Class<{ readonly left: ReadonlyMap<number, number>; readonly right: ReadonlyMap<number, number>; readonly advance: number; readonly bandsPerEm: number }> {
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const bandsPerUnit = (scale * bandsPerEm) / shaped.size;
        const inked = Map.groupBy(
            Outline.text(shaped.placed(Point.zero), shaped.size, face)
                .transform(Transform.make({ a: bandsPerUnit, b: 0, c: -face.font.style(StyleTag.SLANT_RATIO) * bandsPerUnit, d: bandsPerUnit, e: 0, f: 1 / 2 }))
                .flatten(1)
                .toPolygons()
                .filter(Array.isArrayNonEmpty)
                .flatMap((ring) => Array.window([...ring, Array.headNonEmpty(ring)], 2))
                .filter(([from, to]) => from.y !== to.y)
                .flatMap(([from, to]) => {
                    const low = Math.min(from.y, to.y);
                    const high = Math.max(from.y, to.y);
                    const at = (y: number) => (from.x + ((to.x - from.x) * (y - from.y)) / (to.y - from.y)) / bandsPerEm;
                    return Array.range(Math.floor(low), Math.ceil(high) - 1).map((band) => {
                        const entry = at(Math.max(low, band));
                        const exit = at(Math.min(high, band + 1));
                        return { band, left: Math.min(entry, exit), right: Math.max(entry, exit) };
                    });
                }),
            Struct.get('band'),
        );
        return new Profile({ ...Record.map(SIDES, ({ extreme }, side) => new Map(inked.entries().map(([band, crossings]) => [band, extreme.combineAll(crossings.values().map(Struct.get(side)))] as const))), advance: (shaped.advance() / shaped.size) * scale, bandsPerEm });
    };
    static readonly measureGaps = (left: Profile, right: Profile, { following, rise }: { readonly following: Side; readonly rise: number }): ReadonlyMap<number, number> => {
        const { lifted, raised } = Record.map(FOLLOWING_RISE[following], Number.multiply(rise));
        return new Map(Array.filterMap(left.right, ([band, edge]) => Result.map(Result.fromNullishOr(right.left.get(band + lifted - raised), Function.constVoid), (facing) => [band + lifted, left.advance + facing - edge] as const)));
    };

    bound(side: Side, { slant, top, foot }: { readonly slant: number; readonly top: number; readonly foot: number }) {
        const { extreme, inward } = SIDES[side];
        const low = foot * this.bandsPerEm;
        const high = top * this.bandsPerEm;
        const first = Math.ceil(low);
        const last = Math.ceil(high) - 1;
        const line = first <= last ? Array.range(first, last).map((band) => [band, (inward * slant * (band - low)) / (high - low)] as const) : [];
        const edge = this[side];
        const touching = Array.filterMap(line, ([band, x]) => Result.map(Result.fromNullishOr(edge.get(band), Function.constVoid), (inked) => inked - x));
        return Array.match(touching, {
            onEmpty: () => this,
            onNonEmpty: (offsets) => {
                const shift = extreme.combineAll(offsets);
                return new Profile({ ...this, [side]: new Map([...edge, ...line.map(([band, x]) => [band, shift + x] as const)]) });
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
