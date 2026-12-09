import { type RangeOptions, defaults, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { interpolate } from 'colorjs.io/src/util.js';
import { fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorSplineBasis, interpolatorSplineBasisClosed, interpolatorSplineMonotone, interpolatorSplineMonotone2, interpolatorSplineMonotoneClosed, interpolatorSplineNatural, interpolatorSplineNaturalClosed } from 'culori/fn';
import { Array, Function, Number, Option, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Pigment } from '#/spectral/pigment';
import { Spectrum } from '#/spectral/spectrum';

// --- [TYPES] ---------------------------------------------------------------------------

type Interpolation = (typeof Method)['Type'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCS = { shorter: fixupHueShorter, longer: fixupHueLonger, increasing: fixupHueIncreasing, decreasing: fixupHueDecreasing, raw: Function.identity<number[]> } satisfies Record<NonNullable<RangeOptions['hue']>, (hues: number[]) => number[]>;

const SPLINES = {
    basis: interpolatorSplineBasis,
    basisClosed: interpolatorSplineBasisClosed,
    natural: interpolatorSplineNatural,
    naturalClosed: interpolatorSplineNaturalClosed,
    monotone: interpolatorSplineMonotone,
    monotone2: interpolatorSplineMonotone2,
    monotoneClosed: interpolatorSplineMonotoneClosed,
};

// --- [MODELS] --------------------------------------------------------------------------

const Coordinates = {
    space: Schema.optionalKey(Color.fields.space),
    hue: Schema.optionalKey(Schema.Literals(Struct.keys(ARCS))),
    premultiplied: Schema.optionalKey(Schema.Boolean),
};

const Method = Schema.TaggedUnion({
    Linear: Coordinates,
    Spline: { ...Coordinates, curve: Schema.Literals(Struct.keys(SPLINES)) },
    Pigment: { illuminant: Schema.optionalKey(Spectrum.Illuminant), observer: Schema.optionalKey(Spectrum.Observer), adaptation: Schema.optionalKey(Color.Adaptation) },
});

const Sampling = Schema.TaggedUnion({
    Count: { count: Schema.Int.check(Schema.isGreaterThan(0)), method: Schema.optionalKey(Color.Difference) },
    Step: { distance: Schema.Finite.check(Schema.isGreaterThan(0)), method: Schema.optionalKey(Color.Difference) },
});

const Interpolation = Object.assign(Method, {
    Sampling,
    curve: (stops: Array.NonEmptyReadonlyArray<Color>, interpolation: Interpolation = Method.cases.Linear.make({}), progression: (t: number) => number = Function.identity): ((t: number) => Color) => {
        const at = Method.match(interpolation, {
            Linear: (linear) => piecewise(ranges(stops, linear).parts),
            Spline: ({ curve, ...coordinates }) => {
                const { space, hue, premultiplied, parts } = ranges(stops, coordinates);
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
                return piecewise(
                    segments(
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
    sample: (stops: Array.NonEmptyReadonlyArray<Color>, sampling: typeof Sampling.Type, { interpolation, gamut = Color.gamuts.sRGB }: { readonly interpolation?: Interpolation; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] } = {}): Array.NonEmptyReadonlyArray<Color> => {
        const at = Interpolation.curve(stops, interpolation);
        const { method = 'OK' } = sampling;
        const backdrops = [Color.of(gamut.space, [0, 0, 0]), Color.of(gamut.space, [1, 1, 1])] as const;
        const measure = (points: Array.NonEmptyReadonlyArray<{ readonly t: number; readonly color: Color }>) =>
            Array.zipWith(
                points,
                Array.scan(
                    Array.window(points, 2),
                    0,
                    (sum, [from, into]) =>
                        sum +
                        Array.max(
                            Array.map(backdrops, (backdrop) => from.color.compositeOver(backdrop).deltaE(into.color.compositeOver(backdrop), method)),
                            Number.Order,
                        ),
                ),
                (point, sum) => ({ ...point, sum }),
            );
        const refine = (knots: ReturnType<typeof measure>): ReturnType<typeof measure> => {
            const finer = measure(
                Array.prepend(
                    Array.window(knots, 2).flatMap(([from, into]) => {
                        const t = (from.t + into.t) / 2;
                        return [{ t, color: at(t) }, into];
                    }),
                    Array.headNonEmpty(knots),
                ),
            );
            return Math.abs(Array.lastNonEmpty(finer).sum - Array.lastNonEmpty(knots).sum) < 10 ** -defaults.precision ? finer : refine(finer);
        };
        const pieces = Math.max(stops.length - 1, 1);
        const knots = refine(measure(Array.makeBy(pieces + 1, (index) => ({ t: index / pieces, color: at(index / pieces) }))));
        const length = Array.lastNonEmpty(knots).sum;
        const samples = Sampling.match(sampling, { Count: ({ count }) => count, Step: ({ distance }) => Math.ceil(length / distance) + 1 });
        return Array.makeBy(samples, (index) => {
            const target = length * Option.getOrElse(Number.divide(index, samples - 1), () => 0.5);
            const above = Number.clamp(Array.takeWhile(knots, ({ sum }) => sum < target).length, { minimum: 1, maximum: knots.length - 1 });
            const from = Array.getUnsafe(knots, above - 1);
            const into = Array.getUnsafe(knots, above);
            return at(from.t + (into.t - from.t) * Option.getOrElse(Number.divide(target - from.sum, into.sum - from.sum), () => 0)).toGamut({ space: gamut.space });
        });
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const segments = <A, B>(stops: Array.NonEmptyReadonlyArray<A>, segment: (from: A, into: A) => B): Array.NonEmptyReadonlyArray<B> => {
    const tail = Array.tailNonEmpty(stops);
    const [, built] = Array.mapAccum(Array.isReadonlyArrayNonEmpty(tail) ? tail : stops, Array.headNonEmpty(stops), (from, into) => [into, segment(from, into)] as const);
    return built;
};

const ranges = (stops: Array.NonEmptyReadonlyArray<Color>, { space = spaces.OKLab, hue = 'shorter', premultiplied = true }: Omit<Extract<Interpolation, { readonly _tag: 'Linear' }>, '_tag'>) => ({
    space,
    hue,
    premultiplied,
    parts: segments(stops, (from, into) => (t: number) => from.mix(into, { space, hue, premultiplied, ratio: t })),
});

const piecewise =
    (parts: Array.NonEmptyReadonlyArray<(t: number) => Color>) =>
    (t: number): Color => {
        const position = t * parts.length;
        return Option.match(Array.get(parts, Math.floor(position)), {
            onSome: (part) => part(position % 1),
            onNone: () => Array.lastNonEmpty(parts)(1),
        });
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Interpolation };
