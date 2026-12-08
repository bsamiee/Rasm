import { type Methods, defaults, deltaEMethods, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Number, Option, Order, Predicate, Record, Schema, pipe } from 'effect';
import { Color } from '#/color';
import { Interpolation } from '#/interpolation';

// --- [MODELS] --------------------------------------------------------------------------

const Difference = Schema.String.pipe(Schema.refine((method): method is Methods => Predicate.hasProperty(deltaEMethods, `deltaE${method}`), { expected: 'a colorjs deltaE method' }));

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    backdrops: Schema.NonEmptyArray(Color),
    stops: Schema.NonEmptyArray(Color),
}) {
    // --- [SCHEMAS]

    static readonly Sampling = Schema.TaggedUnion({
        Count: { count: Schema.Int.check(Schema.isGreaterThan(0)), method: Schema.optionalKey(Difference) },
        Step: { distance: Schema.Finite.check(Schema.isGreaterThan(0)), method: Schema.optionalKey(Difference) },
    });

    // --- [CONSTRUCTORS]

    static readonly solve = (
        seed: Color,
        { backdrops, targets, gamut = Color.gamuts.sRGB, shift = 0 }: { readonly backdrops: Array.NonEmptyReadonlyArray<Color>; readonly targets: Array.NonEmptyReadonlyArray<Parameters<Color['margin']>[1]>; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts]; readonly shift?: number },
    ): Scale => {
        const [anchor, chroma, hue] = seed.to(spaces.OKLCH).coords;
        const share = Option.match(Option.fromNullOr(hue), {
            onNone: () => 0,
            onSome: (angle) =>
                pipe(
                    seed.gamut(),
                    Option.flatMap((space) => Array.findFirst(Record.values(Color.gamuts), (row) => row.space === space)),
                    Option.getOrElse(() => gamut),
                    (row) => Color.clampUnit((chroma ?? 0) / (row.cusp(angle).coords[1] ?? 1)),
                ),
        });
        const tone = (lightness: number) => Color.of(gamut.oklch, [lightness, share, hue === null ? null : constrain(hue + shift * (lightness - (anchor ?? lightness)))], seed.alpha).to(spaces.OKLCH);
        const extreme = Array.max(
            [0, 1],
            Order.mapInput(Number.Order, (end: number) => {
                const color = tone(end);
                return Array.min(
                    Array.map(targets, (level) => color.margin(backdrops, level)),
                    Number.Order,
                );
            }),
        );
        const from = Array.min(
            Array.map(backdrops, (backdrop) => backdrop.to(spaces.OKLCH).coords[0] ?? 0),
            Order.mapInput(Number.Order, (lightness: number) => Math.abs(extreme - lightness)),
        );
        return Scale.make({
            backdrops,
            stops: pipe(
                targets,
                Array.map((level) =>
                    Option.getOrElse(
                        Color.solve(tone, (color) => color.margin(backdrops, level) >= 1, { from, to: extreme }),
                        () => tone(extreme),
                    ),
                ),
                Array.sortWith(({ coords: [lightness] }) => Math.abs(extreme - (lightness ?? extreme)), Order.flip(Number.Order)),
                Array.dedupeWith((self, that) => self.equals(that)),
            ),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (stops: Array.NonEmptyReadonlyArray<Color>, sampling: typeof Scale.Sampling.Type, { interpolation, gamut = Color.gamuts.sRGB }: { readonly interpolation?: Interpolation; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] } = {}): Array.NonEmptyReadonlyArray<Color> => {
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
        const samples = Scale.Sampling.match(sampling, { Count: ({ count }) => count, Step: ({ distance }) => Math.ceil(length / distance) + 1 });
        return Array.makeBy(samples, (index) => {
            const target = length * Option.getOrElse(Number.divide(index, samples - 1), () => 0.5);
            const above = Number.clamp(Array.takeWhile(knots, ({ sum }) => sum < target).length, { minimum: 1, maximum: knots.length - 1 });
            const from = Array.getUnsafe(knots, above - 1);
            const into = Array.getUnsafe(knots, above);
            return at(from.t + (into.t - from.t) * Option.getOrElse(Number.divide(target - from.sum, into.sum - from.sum), () => 0)).toGamut({ space: gamut.space });
        });
    };

    at(level: Parameters<Color['margin']>[1]): Option.Option<Color> {
        return Array.findFirst(this.stops, (color) => color.margin(this.backdrops, level) >= 1);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
