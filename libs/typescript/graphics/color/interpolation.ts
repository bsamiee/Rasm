import type { RangeOptions } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { interpolate } from 'colorjs.io/src/util.js';
import { fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorSplineBasis, interpolatorSplineBasisClosed, interpolatorSplineMonotone, interpolatorSplineMonotone2, interpolatorSplineMonotoneClosed, interpolatorSplineNatural, interpolatorSplineNaturalClosed } from 'culori/fn';
import { Array, Function, Number, Predicate, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Curve } from '#/curve';
import { Pigment } from '#/spectral/pigment';
import { Spectrum } from '#/spectral/spectrum';

// --- [VALUES] --------------------------------------------------------------------------

const ARCS = { shorter: fixupHueShorter, longer: fixupHueLonger, increasing: fixupHueIncreasing, decreasing: fixupHueDecreasing, raw: Function.identity<number[]> } satisfies Record<NonNullable<RangeOptions['hue']>, (hues: number[]) => number[]>;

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

const Method = Schema.TaggedUnion({ Linear: Curve.Coordinates, Spline: { ...Curve.Coordinates, curve: Schema.Literals(Struct.keys(SPLINES)) }, Pigment: { illuminant: Schema.optionalKey(Spectrum.Illuminant), observer: Schema.optionalKey(Spectrum.Observer), adaptation: Schema.optionalKey(Color.Adaptation) } });

const Sampling = Schema.TaggedUnion({ Count: { count: Schema.Int.check(Schema.isGreaterThan(0)), method: Schema.optionalKey(Color.Difference) }, Step: { distance: Schema.Finite.check(Schema.isGreaterThan(0)), method: Schema.optionalKey(Color.Difference) } });

type Interpolation = (typeof Method)['Type'];

const Interpolation = Object.assign(Method, {
    Sampling,
    curve: (stops: Array.NonEmptyReadonlyArray<Color>, interpolation: Interpolation = Method.cases.Linear.make({}), progression: (t: number) => number = Function.identity): ((t: number) => Color) => {
        const at = Method.match(interpolation, {
            Linear: (linear) => Curve.piecewise(Curve.ranges(stops, linear).parts),
            Spline: ({ curve, ...coordinates }) => {
                const { space, hue, premultiplied, parts } = Curve.ranges(stops, coordinates);
                const through = SPLINES[curve];
                const resolved = Array.append(
                    Array.map(parts, (part) => part(0)),
                    Array.lastNonEmpty(parts)(1),
                );
                const alphas = resolved.map(({ alpha }) => alpha ?? 1);
                const opacity = through(alphas);
                const curves = Array.headNonEmpty(resolved).coords.map((_coord, index) => {
                    const values = resolved.map(({ coords }) => coords[index] ?? 0);
                    return through(index === space.hueIndex ? ARCS[hue](values) : values.map((value, position) => (premultiplied ? value * (alphas[position] ?? 1) : value)));
                });
                return (t: number) => {
                    const alpha = Color.clampUnit(opacity(t));
                    const [first = null, second = null, third = null] = curves.map((along, index) => (index === space.hueIndex ? constrain(along(t)) : Math.max(space.isPolar ? 0 : Number.Number.NEGATIVE_INFINITY, along(t) / (premultiplied && alpha > 0 ? alpha : 1))));
                    return Color.of(space, [first, second, third], alpha);
                };
            },
            Pigment: (pigment) => {
                const viewing = Struct.omit(pigment, ['_tag']);
                return Curve.piecewise(
                    Curve.segments(
                        Array.map(stops, (stop) => ({ paint: Pigment.fromColor(stop), alpha: stop.alpha })),
                        (from, into) => (share: number) =>
                            Pigment.mix(
                                Pigment.Mixture.make([
                                    [from.paint, (1 - share) ** 2],
                                    [into.paint, share ** 2],
                                ]),
                            )
                                .color(viewing)
                                .withAlpha(interpolate(from.alpha, into.alpha, share)),
                    ),
                );
            },
        });
        return (t: number) => at(Color.clampUnit(progression(Color.clampUnit(t))));
    },
    sample: (stops: Array.NonEmptyReadonlyArray<Color>, sampling: typeof Sampling.Type, { interpolation, gamut }: { readonly interpolation?: Interpolation; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] } = {}): Array.NonEmptyReadonlyArray<Color> =>
        Curve.sample(stops, sampling, { at: Interpolation.curve(stops, interpolation), gamut }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Interpolation };
