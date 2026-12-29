import { type Methods, defaults, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { zdiv } from 'colorjs.io/src/util.js';
import { fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorSplineBasis, interpolatorSplineBasisClosed, interpolatorSplineMonotone, interpolatorSplineMonotone2, interpolatorSplineMonotoneClosed, interpolatorSplineNatural, interpolatorSplineNaturalClosed } from 'culori/fn';
import { bisectRight, bisector } from 'd3-array';
import { Array, Data, Function, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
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

const STRETCH_ENDS = bisector(({ start, length }: { readonly start: number; readonly length: number }) => start + length);

// --- [TYPES] ---------------------------------------------------------------------------

type Stops = Array.NonEmptyReadonlyArray<Color>;

type Spacing = { readonly gamut?: typeof Color.Gamut.Type | undefined; readonly method?: Methods | undefined };

class Gradient extends Data.Class<{ readonly colorAt: (position: number) => Color; readonly pieces: number }> {
    static readonly piecewise = (stops: Stops, interpolate: (from: Color, into: Color) => (ratio: number) => Color, positionOf?: (color: Color, index: number) => number): Gradient => {
        const positions = positionOf === undefined ? undefined : stops.map(positionOf);
        const parts = Array.window(stops, 2).map(([from, into]) => interpolate(from, into));
        const uniform = (position: number) => {
            const offset = Color.clampUnit(position) * parts.length;
            return parts[Math.floor(offset)]?.(offset % 1) ?? parts.at(-1)?.(1) ?? stops[0];
        };
        return new Gradient({
            pieces: Number.max(parts.length, 1),
            colorAt:
                positions === undefined
                    ? uniform
                    : (position) => {
                          const index = bisectRight(positions, position);
                          const from = positions[index - 1];
                          const into = positions[index];
                          const endpoint = index === 0 ? stops[0] : Array.lastNonEmpty(stops);
                          return from === undefined || into === undefined ? endpoint : Array.getUnsafe(parts, index - 1)((position - from) / (into - from));
                      },
        });
    };

    static readonly linear = (stops: Stops, interpolation?: typeof Color.Interpolation.Type): Gradient => Gradient.piecewise(stops, (from, into) => Color.interpolate(from, into, interpolation));

    static readonly Interpolation = Schema.Struct({ ...Color.Interpolation.fields, curve: Schema.optionalKey(Schema.Literals(['linear', ...Struct.keys(SPLINES)])) });

    static readonly of = (stops: Stops, { curve = 'linear', ...interpolation }: typeof Gradient.Interpolation.Type = {}): Gradient => {
        const straight = Gradient.linear(stops, interpolation);
        return curve === 'linear' ? straight : Gradient.#splined(straight, SPLINES[curve], interpolation);
    };

    static readonly #splined = ({ colorAt, pieces }: Gradient, spline: (typeof SPLINES)[keyof typeof SPLINES], { space = spaces.OKLab, hue = 'shorter', premultiplied = true }: typeof Color.Interpolation.Type): Gradient => {
        const stopColors = Array.makeBy(pieces + 1, (index) => colorAt(index / pieces));
        const alphas = stopColors.map(({ alpha }) => alpha ?? 1);
        const opacity = spline(alphas);
        const { hueIndex, isPolar } = space;
        const axes = Record.values(space.coords).map((_coord, axis) => {
            const values = stopColors.map(({ coords }) => coords[axis] ?? 0);
            const channel = premultiplied && axis !== hueIndex ? Array.zipWith(values, alphas, Number.multiply) : values;
            const sample = spline(axis === hueIndex ? ARCS[hue](channel) : channel);
            return axis === hueIndex ? (t: number) => constrain(sample(t)) : (t: number, cover: number) => Number.max(isPolar ? 0 : Number.Number.NEGATIVE_INFINITY, sample(t) / cover);
        });
        return new Gradient({
            pieces,
            colorAt: (position) => {
                const t = Color.clampUnit(position);
                const alpha = Color.clampUnit(opacity(t));
                const [first = null, second = null, third = null] = axes.map((axis) => axis(t, premultiplied && alpha > 0 ? alpha : 1));
                return Color.of(space, [first, second, third], alpha);
            },
        });
    };

    withProgression(progression: (position: number) => number): Gradient {
        return new Gradient({ pieces: this.pieces, colorAt: (position) => this.colorAt(progression(Color.clampUnit(position))) });
    }

    samples(count: number, spacing?: Spacing): Array.NonEmptyArray<Color> {
        return this.#sampleEvenly(() => count, spacing);
    }

    steps(distance: number, spacing?: Spacing): Array.NonEmptyArray<Color> {
        return this.#sampleEvenly((length) => Math.ceil(zdiv(length, distance > 0 ? distance : length / 1024)) + 1, spacing);
    }

    #sampleEvenly(count: (length: number) => number, { gamut = 'sRGB', method = 'OK' }: Spacing = {}): Array.NonEmptyArray<Color> {
        const differenceOver = (from: Color, into: Color) => (from.alpha === 1 && into.alpha === 1 ? from.deltaE(into, method) : Number.ReducerMax.combineAll([Color.black, Color.white].map((backdrop) => from.compositeOver(backdrop).deltaE(into.compositeOver(backdrop), method))));
        const knot = (position: number) => ({ position, color: this.colorAt(position) });
        const stretch = (from: ReturnType<typeof knot>, into: ReturnType<typeof knot>) => ({ from, into, length: differenceOver(from.color, into.color) });
        const subdivisions = 4 * this.pieces;
        const coarse = Array.window(
            Array.makeBy(subdivisions + 1, (step) => knot(step / subdivisions)),
            2,
        ).map(([from, into]) => stretch(from, into));
        const allowed = differenceOver(Color.black, Color.white) * 10 ** -defaults.precision;
        const refine = ({ from, into, length }: ReturnType<typeof stretch>): readonly ReturnType<typeof stretch>[] => {
            const width = into.position - from.position;
            const middle = knot((from.position + into.position) / 2);
            const before = stretch(from, middle);
            const after = stretch(middle, into);
            const isEven = Math.abs(before.length - after.length) <= allowed && before.length + after.length - length <= allowed * width;
            return isEven || width <= Number.Number.EPSILON ? [before, after] : [before, after].flatMap(refine);
        };
        const [length, stretches] = Array.mapAccum(coarse.flatMap(refine), 0, (start, segment) => [start + segment.length, { ...segment, start }]);
        const total = count(length);
        return Array.makeBy(total, (index) => {
            const target = length * Option.getOrElse(Number.divide(index, total - 1), () => 0.5);
            const { from, into, start, length: stretchLength } = Array.getUnsafe(stretches, Number.min(STRETCH_ENDS.left(stretches, target), stretches.length - 1));
            const share = zdiv(target - start, stretchLength);
            return this.colorAt((1 - share) * from.position + share * into.position).toGamut({ space: Color.gamuts[gamut].space });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gradient };
