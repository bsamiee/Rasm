import { type PlainColorObject, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { bisector } from 'd3-array';
import { Array, Number, Option, Order, Schema } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = readonly [lightness: number, chroma: number, ...number[]];

const Leaf = Schema.Struct({
    hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360, exclusiveMaximum: true })),
    cusp: Color,
    boundary: Schema.NonEmptyArray(Schema.Tuple([Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))])).check(Schema.makeFilter((boundary) => Array.window(boundary, 2).every(([[below], [above]]) => below <= above) || 'boundary lightness ascends')),
});

class GamutBoundary extends Schema.Class<GamutBoundary, { readonly brand: unique symbol }>('GamutBoundary')({ hues: Schema.NonEmptyArray(Leaf).check(Schema.makeFilter((hues) => Array.window(hues, 2).every(([below, above]) => below.hue < above.hue) || 'hues ascend')) }) {
    static readonly Resolution = Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.brand('Resolution'));

    static readonly fromSurface = (surface: Array.NonEmptyReadonlyArray<PlainColorObject>, resolution: typeof GamutBoundary.Resolution.Type): GamutBoundary => {
        const points = Array.map(surface, (plain) => {
            const [lightness, chroma, hue] = Color.fromPlain(plain).components(spaces.OKLCH);
            return [Color.clampUnit(lightness), chroma, constrain(hue)] as const;
        });
        const [black] = Array.min(points, BY_LIGHTNESS);
        const [white] = Array.max(points, BY_LIGHTNESS);
        const leaves = Map.groupBy(points, (point) => Math.round((point[2] * resolution) / 360) % resolution);
        return GamutBoundary.make({
            hues: Array.makeBy(resolution, (index) => {
                const hue = (index * 360) / resolution;
                const crests = Map.groupBy(leaves.get(index) ?? [], ([lightness]) => Math.min(Math.floor(lightness * resolution), resolution - 1))
                    .values()
                    .toArray()
                    .filter(Array.isArrayNonEmpty)
                    .map(Array.max(BY_CHROMA))
                    .toSorted(BY_LIGHTNESS)
                    .map(([lightness, chroma]) => [lightness, chroma] as const);
                const boundary = Array.prepend(Array.append(crests, [white, 0] as const), [black, 0] as const);
                const [lightness, chroma] = Array.max(boundary, BY_CHROMA);
                return { hue, cusp: Color.of(spaces.OKLCH, [lightness, chroma, hue]), boundary };
            }),
        });
    };

    maxChroma(lightness: number, hue: number): number {
        return Option.getOrElse(this.#bound(lightness, hue), () => 0);
    }

    cusp(hue: number): Color {
        const { below, above } = this.#between(hue);
        const [lightness, chroma] = Array.max(
            Array.map(Array.appendAll(below.boundary, above.boundary), ([level]) => [level, this.maxChroma(level, hue)] as const),
            BY_CHROMA,
        );
        return Color.of(spaces.OKLCH, [lightness, chroma, constrain(hue)]);
    }

    contains(color: Color): boolean {
        const [lightness, chroma, hue] = color.components(spaces.OKLCH);
        return Option.exists(this.#bound(lightness, hue), (bound) => chroma <= bound);
    }

    volume(): number {
        const signed = this.hues.flatMap((left, index) => {
            const right = Array.getUnsafe(this.hues, (index + 1) % this.hues.length);
            const levels = Array.sort(Array.dedupe([...left.boundary, ...right.boundary].map(([lightness]) => lightness)), Number.Order);
            const edge = ({ hue, boundary }: typeof Leaf.Type) =>
                Array.window(
                    levels.map((lightness) => Color.fromPlain({ space: spaces.OKLCH, coords: [lightness, Option.getOrElse(chromaAt(boundary, lightness), () => 0), hue] }).components(spaces.Lab)),
                    2,
                );
            return Array.zipWith(edge(left), edge(right), ([a, c], [b, d]) => determinant(a, b, d) + determinant(a, d, c));
        });
        return Math.abs(Number.sumAll(signed)) / 6;
    }

    #between(hue: number) {
        const turn = constrain(hue);
        const next = LEAVES.right(this.hues, turn);
        const below = Array.getUnsafe(this.hues, (next + this.hues.length - 1) % this.hues.length);
        const above = Array.getUnsafe(this.hues, next % this.hues.length);
        return { below, above, share: Option.getOrElse(Number.divide(constrain(turn - below.hue), constrain(above.hue - below.hue)), () => 0) };
    }

    #bound(lightness: number, hue: number): Option.Option<number> {
        const { below, above, share } = this.#between(hue);
        return Option.zipWith(chromaAt(below.boundary, lightness), chromaAt(above.boundary, lightness), (from, into) => from + (into - from) * share);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const LEAVES = bisector(({ hue }: typeof Leaf.Type) => hue);

const LEVELS = bisector(([lightness]: Coordinates) => lightness);

const BY_LIGHTNESS = Order.mapInput(Order.Number, ([lightness]: Coordinates) => lightness);

const BY_CHROMA = Order.mapInput(Order.Number, ([, chroma]: Coordinates) => chroma);

const chromaAt = (boundary: (typeof Leaf.Type)['boundary'], lightness: number): Option.Option<number> => {
    const index = LEVELS.left(boundary, lightness);
    return Option.all([Array.get(boundary, Number.max(index - 1, 0)), Array.get(boundary, index)]).pipe(
        Option.filter(([[low]]) => low <= lightness),
        Option.map(([[low, from], [high, into]]) => from + (into - from) * Option.getOrElse(Number.divide(lightness - low, high - low), () => 0)),
    );
};

const determinant = ([ax, ay, az]: readonly [number, number, number], [bx, by, bz]: readonly [number, number, number], [cx, cy, cz]: readonly [number, number, number]) => ax * (by * cz - bz * cy) + ay * (bz * cx - bx * cz) + az * (bx * cy - by * cx);

// --- [EXPORTS] -------------------------------------------------------------------------

export { GamutBoundary };
