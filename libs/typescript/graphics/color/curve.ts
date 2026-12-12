import { type RangeOptions, defaults, spaces } from 'colorjs.io/fn';
import { Array, Function, Number, Option, Schema } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

type CoordinatesInput = {
    readonly space?: (typeof Color.fields.space)['Type'] | undefined;
    readonly hue?: NonNullable<RangeOptions['hue']> | undefined;
    readonly premultiplied?: boolean | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const HUES = ['shorter', 'longer', 'increasing', 'decreasing', 'raw'] as const satisfies readonly NonNullable<RangeOptions['hue']>[];

// --- [OPERATIONS] ----------------------------------------------------------------------

const segments = <A, B>(stops: Array.NonEmptyReadonlyArray<A>, segment: (from: A, into: A) => B): Array.NonEmptyReadonlyArray<B> => {
    const tail = Array.tailNonEmpty(stops);
    const [, built] = Array.mapAccum(Array.isReadonlyArrayNonEmpty(tail) ? tail : stops, Array.headNonEmpty(stops), (from, into) => [into, segment(from, into)] as const);
    return built;
};

const ranges = (stops: Array.NonEmptyReadonlyArray<Color>, { space = spaces.OKLab, hue = 'shorter', premultiplied = true }: CoordinatesInput = {}) => ({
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

const linear = (stops: Array.NonEmptyReadonlyArray<Color>, coordinates?: CoordinatesInput, progression: (t: number) => number = Function.identity): ((t: number) => Color) => {
    const at = piecewise(ranges(stops, coordinates).parts);
    return (t: number) => at(Color.clampUnit(progression(Color.clampUnit(t))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Curve = {
    Coordinates: {
        space: Schema.optionalKey(Color.fields.space),
        hue: Schema.optionalKey(Schema.Literals(HUES)),
        premultiplied: Schema.optionalKey(Schema.Boolean),
    },
    segments,
    ranges,
    piecewise,
    linear,
    sample: (
        stops: Array.NonEmptyReadonlyArray<Color>,
        sampling: { readonly _tag: 'Count'; readonly count: number; readonly method?: (typeof Color.Difference)['Type'] | undefined } | { readonly _tag: 'Step'; readonly distance: number; readonly method?: (typeof Color.Difference)['Type'] | undefined },
        { at = linear(stops), gamut = Color.gamuts.sRGB }: { readonly at?: ((t: number) => Color) | undefined; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] | undefined } = {},
    ): Array.NonEmptyReadonlyArray<Color> => {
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
        const samples = sampling._tag === 'Count' ? sampling.count : Math.ceil(length / sampling.distance) + 1;
        return Array.makeBy(samples, (index) => {
            const target = length * Option.getOrElse(Number.divide(index, samples - 1), () => 0.5);
            const above = Number.clamp(Array.takeWhile(knots, ({ sum }) => sum < target).length, { minimum: 1, maximum: knots.length - 1 });
            const from = Array.getUnsafe(knots, above - 1);
            const into = Array.getUnsafe(knots, above);
            return at(from.t + (into.t - from.t) * Option.getOrElse(Number.divide(target - from.sum, into.sum - from.sum), () => 0)).toGamut({ space: gamut.space });
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Curve };
