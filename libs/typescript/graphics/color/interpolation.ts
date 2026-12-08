import { type RangeOptions, range, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { interpolate } from 'colorjs.io/src/util.js';
import { fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorSplineBasis, interpolatorSplineBasisClosed, interpolatorSplineMonotone, interpolatorSplineMonotone2, interpolatorSplineMonotoneClosed, interpolatorSplineNatural, interpolatorSplineNaturalClosed } from 'culori/fn';
import { Array, Function, Number, Option, Record, Schema, Struct } from 'effect';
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

const Interpolation = Object.assign(Method, {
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
                        (from, into) => {
                            const sides = Record.map(Pigment.fields, (_schema, side) => {
                                const grid = from.paint[side];
                                return { grid, bands: Array.zip(grid.values, into.paint[side].resample({ start: grid.start, step: grid.step, count: grid.values.length }).values) };
                            });
                            return (share: number) =>
                                Pigment.make(Record.map(sides, ({ grid, bands }) => Spectrum.make({ ...grid, values: Array.map(bands, ([held, added]) => (1 - share) ** 2 * held + share ** 2 * added) })))
                                    .color(viewing)
                                    .withAlpha(interpolate(from.alpha, into.alpha, share));
                        },
                    ),
                );
            },
        });
        return (t: number) => at(Color.clampUnit(progression(Color.clampUnit(t))));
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
    parts: segments(stops, (from, into) => {
        const segment = range(from.toPlain(), into.toPlain(), { space, hue, premultiplied });
        return (t: number) => Color.fromPlain(segment(t));
    }),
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
