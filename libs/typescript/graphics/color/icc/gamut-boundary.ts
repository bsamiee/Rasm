import { type PlainColorObject, spaces, to } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Number, Option, Order, Schema } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = readonly [number, number, ...number[]];

// --- [CONSTANTS] -----------------------------------------------------------------------

const BY_LIGHTNESS = Order.mapInput(Order.Number, ([lightness]: Coordinates) => lightness);

const BY_CHROMA = Order.mapInput(Order.Number, ([, chroma]: Coordinates) => chroma);

// --- [MODELS] --------------------------------------------------------------------------

const Leaf = Schema.Struct({
    hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360, exclusiveMaximum: true })),
    cusp: Color,
    boundary: Schema.NonEmptyArray(Schema.Tuple([Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))])).check(Schema.makeFilter((boundary) => Array.window(boundary, 2).every(([[below], [above]]) => below <= above) || 'boundary lightness ascends')),
});

class GamutBoundary extends Schema.Class<GamutBoundary, { readonly brand: unique symbol }>('GamutBoundary')({
    hues: Schema.NonEmptyArray(Leaf).check(Schema.makeFilter((hues) => Array.window(hues, 2).every(([below, above]) => below.hue < above.hue) || 'hues ascend')),
}) {
    // --- [SCHEMAS]

    static readonly Resolution = Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.brand('Resolution'));

    // --- [CONSTRUCTORS]

    static readonly fromSurface = (surface: Array.NonEmptyReadonlyArray<PlainColorObject>, resolution: typeof GamutBoundary.Resolution.Type): GamutBoundary => {
        const points = Array.map(surface, (plain) => {
            const [lightness, chroma, hue] = to(plain, spaces.OKLCH).coords;
            return [Color.clampUnit(lightness ?? 0), chroma ?? 0, constrain(hue ?? 0)] as const;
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

    // --- [MEASUREMENTS]

    maxChroma(lightness: number, hue: number): number {
        return Option.getOrElse(chromaOf(this.hues, lightness, hue), () => 0);
    }

    cusp(hue: number): Color {
        const { below, above } = around(this.hues, hue);
        const [lightness, chroma] = Array.max(
            Array.map(Array.appendAll(below.boundary, above.boundary), ([level]) => [level, this.maxChroma(level, hue)] as const),
            BY_CHROMA,
        );
        return Color.of(spaces.OKLCH, [lightness, chroma, constrain(hue)]);
    }

    contains(color: Color): boolean {
        const [lightness, chroma, hue] = color.to(spaces.OKLCH).coords;
        return Option.exists(chromaOf(this.hues, lightness ?? 0, hue ?? 0), (bound) => (chroma ?? 0) <= bound);
    }

    volume(): number {
        const leaves = this.hues.map(({ hue, boundary }) => boundary.map(([lightness, chroma]) => ({ lightness, at: to({ space: spaces.OKLCH, coords: [lightness, chroma, hue], alpha: 1 }, spaces.Lab).coords.map((coord) => coord ?? 0) })));
        return (
            Math.abs(
                Number.sumAll(
                    Array.zip(leaves, [...leaves.slice(1), ...leaves.slice(0, 1)]).flatMap(([left, right]) =>
                        Array.unfold<readonly [number, number], number>([0, 0], ([i, j]) => {
                            const [ax = 0, ay = 0, az = 0] = Array.getUnsafe(left, i).at;
                            const [cx = 0, cy = 0, cz = 0] = Array.getUnsafe(right, j).at;
                            return Array.get(left, i + 1).pipe(
                                Option.filter((next) => !Option.exists(Array.get(right, j + 1), (other) => other.lightness < next.lightness)),
                                Option.map((next) => [next, [i + 1, j]] as const),
                                Option.orElse(() => Option.map(Array.get(right, j + 1), (next) => [next, [i, j + 1]] as const)),
                                Option.map(
                                    ([
                                        {
                                            at: [bx = 0, by = 0, bz = 0],
                                        },
                                        state,
                                    ]) => [ax * (by * cz - bz * cy) + ay * (bz * cx - bx * cz) + az * (bx * cy - by * cx), state] as const,
                                ),
                            );
                        }),
                    ),
                ),
            ) / 6
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lowerBound = <A>(items: readonly A[], [low, high]: readonly [number, number], matches: (item: A) => boolean): number => {
    const middle = (low + high) >>> 1;
    const range = matches(Array.getUnsafe(items, middle)) ? ([low, middle] as const) : ([middle + 1, high] as const);
    return low >= high ? low : lowerBound(items, range, matches);
};

const around = (hues: GamutBoundary['hues'], hue: number) => {
    const turn = constrain(hue);
    const index = turn < Array.headNonEmpty(hues).hue || turn >= Array.lastNonEmpty(hues).hue ? hues.length - 1 : lowerBound(hues, [0, hues.length - 1], (leaf) => leaf.hue > turn) - 1;
    const below = Array.getUnsafe(hues, index);
    const above = Array.getUnsafe(hues, (index + 1) % hues.length);
    return { below, above, share: Option.getOrElse(Number.divide(constrain(turn - below.hue), constrain(above.hue - below.hue)), () => 0) };
};

const chromaAt = (boundary: GamutBoundary['hues'][number]['boundary'], lightness: number) =>
    Option.liftPredicate(boundary, (items) => items.length >= 2 && lightness >= Array.headNonEmpty(items)[0] && lightness <= Array.lastNonEmpty(items)[0]).pipe(
        Option.map((items) => {
            const upperIndex = lowerBound(items, [1, items.length - 1], ([level]) => level >= lightness);
            const [low, lower] = Array.getUnsafe(items, upperIndex - 1);
            const [high, upper] = Array.getUnsafe(items, upperIndex);
            return high === low ? lower : lower + ((upper - lower) * (lightness - low)) / (high - low);
        }),
    );

const chromaOf = (hues: GamutBoundary['hues'], lightness: number, hue: number) => {
    const { below, above, share } = around(hues, hue);
    return Option.zipWith(chromaAt(below.boundary, lightness), chromaAt(above.boundary, lightness), (low, high) => low + (high - low) * share);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { GamutBoundary };
