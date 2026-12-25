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

type Spacing = { readonly gamut?: typeof Color.Gamut.Type | undefined; readonly method?: Methods | undefined };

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

    #spaced(count: (length: number) => number, { gamut = 'sRGB', method = 'OK' }: Spacing = {}): Array.NonEmptyArray<Color> {
        const apart = (from: Color, into: Color) =>
            Array.max(
                Array.map(Array.make(Color.black, Color.white), (backdrop) => from.compositeOver(backdrop).deltaE(into.compositeOver(backdrop), method)),
                Number.Order,
            );
        const knot = (position: number) => ({ position, color: this.at(position) });
        const stretch = (from: ReturnType<typeof knot>, into: ReturnType<typeof knot>) => ({ from, into, length: apart(from.color, into.color) });
        const coarse = Array.window(
            Array.map(Array.range(0, 4 * this.pieces), (step) => knot(step / (4 * this.pieces))),
            2,
        ).map(([from, into]) => stretch(from, into));
        const allowed = apart(Color.black, Color.white) * 10 ** -defaults.precision;
        const refine = ({ from, into, length }: ReturnType<typeof stretch>): readonly ReturnType<typeof stretch>[] => {
            const width = into.position - from.position;
            const middle = knot((from.position + into.position) / 2);
            const before = stretch(from, middle);
            const after = stretch(middle, into);
            const isEven = Math.abs(before.length - after.length) <= allowed && before.length + after.length - length <= allowed * width;
            return isEven || width <= Number.Number.EPSILON ? [before, after] : [before, after].flatMap(refine);
        };
        const [length, stretches] = Array.mapAccum(coarse.flatMap(refine), 0, (start, held) => [start + held.length, { ...held, start }]);
        const total = count(length);
        return Array.makeBy(total, (index) => {
            const target = length * Option.getOrElse(Number.divide(index, total - 1), () => 0.5);
            const {
                from,
                into,
                start,
                length: reach,
            } = Option.getOrElse(
                Array.findFirst(stretches, (held) => held.start + held.length >= target),
                () => Array.getUnsafe(stretches, stretches.length - 1),
            );
            const share = Option.getOrElse(Number.divide(target - start, reach), () => 0);
            return this.at((1 - share) * from.position + share * into.position).toGamut({ space: Color.gamuts[gamut].space });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gradient };
