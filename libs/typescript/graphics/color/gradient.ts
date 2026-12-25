import { type Methods, defaults, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorSplineBasis, interpolatorSplineBasisClosed, interpolatorSplineMonotone, interpolatorSplineMonotone2, interpolatorSplineMonotoneClosed, interpolatorSplineNatural, interpolatorSplineNaturalClosed } from 'culori/fn';
import { Array, Data, Function, Number, Option, Predicate, Record } from 'effect';
import { Color } from '#/color';

// --- [VALUES] --------------------------------------------------------------------------

const ARCS = { shorter: fixupHueShorter, longer: fixupHueLonger, increasing: fixupHueIncreasing, decreasing: fixupHueDecreasing, raw: Function.identity<number[]> };

const natural =
    (solved: typeof interpolatorSplineNatural, basis: typeof interpolatorSplineBasis) =>
    (values: number[]): ReturnType<typeof basis> =>
        Predicate.isTupleOf(values, 3) ? basis([values[0], (6 * values[1] - values[0] - values[2]) / 4, values[2]]) : solved(values);

const SPLINES = {
    basis: interpolatorSplineBasis,
    basisClosed: interpolatorSplineBasisClosed,
    natural: natural(interpolatorSplineNatural, interpolatorSplineBasis),
    naturalClosed: natural(interpolatorSplineNaturalClosed, interpolatorSplineBasisClosed),
    monotone: interpolatorSplineMonotone,
    monotone2: interpolatorSplineMonotone2,
    monotoneClosed: interpolatorSplineMonotoneClosed,
};

// --- [TYPES] ---------------------------------------------------------------------------

type Stops = Array.NonEmptyReadonlyArray<Color>;

type Spacing = { readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] | undefined; readonly method?: Methods | undefined };

class Gradient extends Data.Class<{ readonly at: (position: number) => Color; readonly pieces: number }> {
    static readonly piecewise = (stops: Stops, between: (from: Color, into: Color) => (ratio: number) => Color): Gradient => {
        const parts = Array.window(stops, 2).map(([from, into]) => between(from, into));
        return new Gradient({
            pieces: Number.max(parts.length, 1),
            at: (position) => {
                const along = Color.clampUnit(position) * parts.length;
                return Option.match(Array.get(parts, Math.floor(along)), { onNone: () => parts.at(-1)?.(1) ?? Array.headNonEmpty(stops), onSome: (part) => part(along % 1) });
            },
        });
    };

    static readonly linear = (stops: Stops, interpolation?: typeof Color.Interpolation.Type): Gradient => Gradient.piecewise(stops, (from, into) => Color.between(from, into, interpolation));

    static readonly spline = (stops: Stops, { curve = 'natural', space = spaces.OKLab, hue = 'shorter', premultiplied = true }: typeof Color.Interpolation.Type & { readonly curve?: keyof typeof SPLINES | undefined } = {}): Gradient => {
        const { at, pieces } = Gradient.linear(stops, { space, hue, premultiplied });
        const through = Array.makeBy(pieces + 1, (index) => at(index / pieces));
        const alphas = through.map(({ alpha }) => alpha ?? 1);
        const opacity = SPLINES[curve](alphas);
        const axes = Record.values(space.coords).map((_coord, axis) => {
            const values = through.map(({ coords }) => coords[axis] ?? 0);
            const turning = SPLINES[curve](ARCS[hue](values));
            const covered = SPLINES[curve](premultiplied ? Array.zipWith(values, alphas, Number.multiply) : values);
            return axis === space.hueIndex ? (t: number) => constrain(turning(t)) : (t: number, cover: number) => Number.max(space.isPolar ? 0 : Number.Number.NEGATIVE_INFINITY, covered(t) / cover);
        });
        return new Gradient({
            pieces,
            at: (position) => {
                const t = Color.clampUnit(position);
                const alpha = Color.clampUnit(opacity(t));
                const [first = null, second = null, third = null] = axes.map((axis) => axis(t, premultiplied && alpha > 0 ? alpha : 1));
                return Color.of(space, [first, second, third], alpha);
            },
        });
    };

    eased(progression: (position: number) => number): Gradient {
        return new Gradient({ pieces: this.pieces, at: (position) => this.at(progression(Color.clampUnit(position))) });
    }

    samples(count: number, spacing?: Spacing): Array.NonEmptyArray<Color> {
        return this.#spaced(() => count, spacing);
    }

    steps(distance: number, spacing?: Spacing): Array.NonEmptyArray<Color> {
        return this.#spaced((length) => Math.ceil(length / distance) + 1, spacing);
    }

    #spaced(count: (length: number) => number, { gamut = Color.gamuts.sRGB, method = 'OK' }: Spacing = {}): Array.NonEmptyArray<Color> {
        const apart = (from: Color, into: Color) =>
            Array.max(
                Array.map(Array.make(Color.black, Color.white), (backdrop) => from.compositeOver(backdrop).deltaE(into.compositeOver(backdrop), method)),
                Number.Order,
            );
        const measured = (positions: Array.NonEmptyReadonlyArray<number>) =>
            Array.zip(
                positions,
                Array.scan(Array.window(Array.map(positions, this.at), 2), 0, (sum, [from, into]) => sum + apart(from, into)),
            );
        const halved = (values: Array.NonEmptyReadonlyArray<number>) =>
            Array.prepend(
                Array.window(values, 2).flatMap(([from, into]) => [(from + into) / 2, into]),
                Array.headNonEmpty(values),
            );
        const refine = (knots: ReturnType<typeof measured>): ReturnType<typeof measured> => {
            const [positions, sums] = Array.unzip(knots);
            const finer = measured(halved(positions));
            const [, total] = Array.lastNonEmpty(finer);
            return Array.zipWith(finer, halved(sums), ([, sum], expected) => Math.abs(sum - expected)).every((error) => error <= total * 10 ** -defaults.precision) ? finer : refine(finer);
        };
        const knots = refine(measured(Array.makeBy(4 * this.pieces + 1, (index) => index / (4 * this.pieces))));
        const [, length] = Array.lastNonEmpty(knots);
        const total = count(length);
        return Array.makeBy(total, (index) => {
            const target = length * Option.getOrElse(Number.divide(index, total - 1), () => 0.5);
            const above = Number.clamp(
                knots.findIndex(([, sum]) => sum >= target),
                { minimum: 1, maximum: knots.length - 1 },
            );
            const [[from, before], [into, after]] = [Array.getUnsafe(knots, above - 1), Array.getUnsafe(knots, above)];
            return this.at(from + (into - from) * Option.getOrElse(Number.divide(target - before, after - before), () => 0)).toGamut({ space: gamut.space });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gradient };
