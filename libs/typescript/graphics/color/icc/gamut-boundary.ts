import { degToRad, lerp } from '@texel/color';
import { type PlainColorObject, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { zdiv } from 'colorjs.io/src/util.js';
import { bisectLeft, bisector } from 'd3-array';
import { Array, Number, Option, Order, Predicate, Schema } from 'effect';
import { determinant } from 'ml-matrix';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = readonly [lightness: number, chroma: number, ...number[]];

const Leaf = Schema.Struct({
    hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360, exclusiveMaximum: true })),
    cusp: Color,
    boundary: Schema.NonEmptyArray(Schema.Tuple([Color.UnitInterval, Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))])).check(Schema.makeFilter((boundary) => Array.window(boundary, 2).every(([[below], [above]]) => below <= above) || 'boundary lightness ascends')),
});

class GamutBoundary extends Schema.Class<GamutBoundary, { readonly brand: unique symbol }>('GamutBoundary')({ hues: Schema.NonEmptyArray(Leaf).check(Schema.makeFilter((hues) => Array.window(hues, 2).every(([below, above]) => below.hue < above.hue) || 'hues ascend')) }) {
    static readonly Resolution = Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.brand('Resolution'));

    static readonly fromSurface = (
        { points, triangles }: { readonly points: Array.NonEmptyReadonlyArray<PlainColorObject>; readonly triangles: readonly (readonly [number, number, number])[] },
        { hues, levels }: { readonly hues: Array.NonEmptyReadonlyArray<number>; readonly levels: typeof GamutBoundary.Resolution.Type },
    ): GamutBoundary => {
        const vertices = Array.map(points, (plain) => Color.convert(plain.coords, plain.space, spaces.OKLab));
        const black = Color.clampUnit(Array.min(vertices, BY_LIGHTNESS)[0]);
        const white = Color.clampUnit(Array.max(vertices, BY_LIGHTNESS)[0]);
        const sortedHues = Array.sort(Array.dedupe(Array.map(hues, constrain)), Number.Order);
        const trianglesByHue = Map.groupBy(
            triangles.flatMap((corners) =>
                findSpannedHues(
                    sortedHues,
                    corners.map((corner) => Array.getUnsafe(vertices, corner)),
                ).map((leaf) => ({ leaf, corners })),
            ),
            ({ leaf }) => leaf,
        );
        return GamutBoundary.make({
            hues: Array.map(sortedHues, (hue, leaf) => {
                const cosine = Math.cos(degToRad(hue));
                const sine = Math.sin(degToRad(hue));
                const rotate = (corner: number) => {
                    const [lightness, a, b] = Array.getUnsafe(vertices, corner);
                    return { lightness, radial: a * cosine + b * sine, tangential: b * cosine - a * sine };
                };
                const cuts = (trianglesByHue.get(leaf) ?? []).flatMap(({ corners: [first, second, third] }) => {
                    const ends = Array.window([first, second, third, first].map(rotate), 2)
                        .filter(([from, into]) => from.tangential < 0 !== into.tangential < 0)
                        .map(([from, into]) => {
                            const share = from.tangential / (from.tangential - into.tangential);
                            return [lerp(from.lightness, into.lightness, share), lerp(from.radial, into.radial, share)] as const;
                        })
                        .toSorted(BY_LIGHTNESS);
                    return Predicate.isTupleOf(ends, 2) ? [ends] : [];
                });
                const widest = (lightness: number) => Number.ReducerMax.combineAll([0, ...cuts.filter(([[low], [high]]) => Number.between(lightness, { minimum: low, maximum: high })).map(chromaBetween(lightness))]);
                const [cuspLightness, cuspChroma] = Array.max(Array.append<Coordinates, Coordinates>(cuts.flat(), [black, 0]), BY_CHROMA);
                const boundary = Array.map(
                    Array.sort(
                        Array.append(
                            Array.makeBy(levels, (step) => black + ((white - black) * step) / (levels - 1)),
                            cuspLightness,
                        ),
                        Number.Order,
                    ),
                    (lightness) => [lightness, widest(lightness)] as const,
                );
                return { hue, cusp: Color.of(spaces.OKLCH, [cuspLightness, cuspChroma, hue]), boundary };
            }),
        });
    };

    maxChroma(lightness: number, hue: number): number {
        return Option.getOrElse(this.#findChromaLimit(lightness, hue), () => 0);
    }

    cusp(hue: number): Color {
        const { below, above } = this.#findNeighbors(hue);
        const [lightness, chroma] = Array.max(
            Array.map(Array.appendAll(below.boundary, above.boundary), ([level]) => [level, this.maxChroma(level, hue)] as const),
            BY_CHROMA,
        );
        return Color.of(spaces.OKLCH, [lightness, chroma, constrain(hue)]);
    }

    contains(color: Color): boolean {
        const [lightness, chroma, hue] = color.components(spaces.OKLCH);
        return Option.exists(this.#findChromaLimit(lightness, hue), (bound) => chroma <= bound);
    }

    volume(): number {
        const signedVolumes = this.hues.flatMap((left, index) => {
            const right = Array.getUnsafe(this.hues, (index + 1) % this.hues.length);
            const levels = Array.sort(Array.dedupe([...left.boundary, ...right.boundary].map(([lightness]) => lightness)), Number.Order);
            const edge = ({ hue, boundary }: typeof Leaf.Type) =>
                Array.window(
                    levels.map((lightness) => Color.convert([lightness, Option.getOrElse(chromaAt(boundary, lightness), () => 0), hue], spaces.OKLCH, spaces.Lab)),
                    2,
                );
            return Array.zipWith(edge(left), edge(right), ([a, c], [b, d]) => determinant([a, b, d]) + determinant([a, d, c]));
        });
        return Math.abs(Number.sumAll(signedVolumes)) / 6;
    }

    #findNeighbors(hue: number) {
        const angle = constrain(hue);
        const next = HUE_BISECTOR.right(this.hues, angle);
        const below = Array.getUnsafe(this.hues, (next + this.hues.length - 1) % this.hues.length);
        const above = Array.getUnsafe(this.hues, next % this.hues.length);
        return { below, above, share: zdiv(constrain(angle - below.hue), constrain(above.hue - below.hue)) };
    }

    #findChromaLimit(lightness: number, hue: number): Option.Option<number> {
        const { below, above, share } = this.#findNeighbors(hue);
        return Option.zipWith(chromaAt(below.boundary, lightness), chromaAt(above.boundary, lightness), (from, into) => lerp(from, into, share));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const HUE_BISECTOR = bisector(({ hue }: typeof Leaf.Type) => hue);

const LIGHTNESS_BISECTOR = bisector(([lightness]: Coordinates) => lightness);

const BY_LIGHTNESS = Order.mapInput(Order.Number, ([lightness]: Coordinates) => lightness);

const BY_CHROMA = Order.mapInput(Order.Number, ([, chroma]: Coordinates) => chroma);

const chromaBetween =
    (lightness: number) =>
    ([[low, from], [high, into]]: readonly [Coordinates, Coordinates]): number =>
        lerp(from, into, zdiv(lightness - low, high - low));

const chromaAt = (boundary: Array.NonEmptyReadonlyArray<Coordinates>, lightness: number): Option.Option<number> => {
    const index = LIGHTNESS_BISECTOR.left(boundary, lightness);
    return Option.all([Array.get(boundary, Number.max(index - 1, 0)), Array.get(boundary, index)]).pipe(
        Option.filter(([[low]]) => low <= lightness),
        Option.map(chromaBetween(lightness)),
    );
};

const findSpannedHues = (hues: Array.NonEmptyReadonlyArray<number>, corners: readonly (readonly [number, number, number])[]): readonly number[] => {
    const angles = corners.flatMap((corner) => Array.fromNullishOr(spaces.OKLab.to(spaces.OKLCH, [...corner])[2]));
    const [first = 0] = angles;
    const offsets = angles.map((angle) => constrain(angle - first + 180) - 180);
    const start = first + Number.ReducerMin.combineAll(offsets);
    const width = Number.ReducerMax.combineAll(offsets) - Number.ReducerMin.combineAll(offsets);
    const from = bisectLeft(hues, constrain(start));
    return Array.unfold(from, (position) =>
        Option.map(
            Option.liftPredicate(position % hues.length, (leaf) => position < from + hues.length && constrain(Array.getUnsafe(hues, leaf) - start) <= width),
            (leaf) => [leaf, position + 1] as const,
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { GamutBoundary };
