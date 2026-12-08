import { defaults, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Function, Number, Option, Order, Record, Schema, pipe } from 'effect';
import { Color } from '#/color';

// --- [MODELS] --------------------------------------------------------------------------

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    backdrops: Schema.NonEmptyArray(Color),
    stops: Schema.NonEmptyArray(Color),
}) {
    // --- [CONSTRUCTORS]

    static readonly solve = (
        seed: Color,
        { backdrops, targets, gamut = Color.gamuts.sRGB, shift = 0 }: { readonly backdrops: Array.NonEmptyReadonlyArray<Color>; readonly targets: Array.NonEmptyReadonlyArray<Parameters<Color['margin']>[1]>; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts]; readonly shift?: number },
    ): Scale => {
        const [anchor, share, hue] = pipe(
            seed.gamut(),
            Option.flatMap((space) => Array.findFirst(Record.values(Color.gamuts), (row) => row.space === space)),
            Option.getOrElse(() => gamut),
            (source) => seed.to(source.oklch).coords,
        );
        const tone = (lightness: number) => Color.of(gamut.oklch, [lightness, Color.clampUnit(share ?? 0), hue === null ? null : constrain(hue + shift * (lightness - (anchor ?? lightness)))], seed.alpha).to(spaces.OKLCH);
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
        const limit = tone(extreme).luminance();
        const nearest = Array.min(
            Array.map(backdrops, (backdrop) => Math.abs(backdrop.luminance() - limit)),
            Number.Order,
        );
        return Scale.make({
            backdrops,
            stops: pipe(
                targets,
                Array.map(
                    (level) =>
                        Array.range(1, Math.ceil(defaults.precision * Math.log2(10))).reduce(
                            (bound) => {
                                const middle = (bound.pass + bound.fail) / 2;
                                const color = tone(middle);
                                return Math.abs(color.luminance() - limit) < nearest && color.margin(backdrops, level) >= 1 ? { pass: middle, fail: bound.fail } : { pass: bound.pass, fail: middle };
                            },
                            { pass: extreme, fail: 1 - extreme },
                        ).pass,
                ),
                Array.sort(Order.flip(Order.mapInput(Number.Order, (lightness: number) => Math.abs(lightness - extreme)))),
                Array.dedupe,
                Array.map(tone),
            ),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (stops: Array.NonEmptyReadonlyArray<Color>, count: number, { gamut = spaces.sRGB, ...options }: NonNullable<Parameters<typeof Color.interpolate>[1]> & { readonly gamut?: Color['space'] } = {}): Array.NonEmptyReadonlyArray<Color> => {
        const at = Color.interpolate(stops, options);
        const positions = Array.makeBy(count, Function.identity);
        return Array.map(positions, (index) => at(Number.divide(index, positions.length - 1).pipe(Option.getOrElse(() => 0.5))).toGamut({ space: gamut }));
    };

    at(level: Parameters<Color['margin']>[1]): Option.Option<Color> {
        return Array.findFirst(this.stops, (color) => color.margin(this.backdrops, level) >= 1);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
