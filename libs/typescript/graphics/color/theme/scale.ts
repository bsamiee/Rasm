import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Number, Option, Order, Record, Schema, pipe } from 'effect';
import { Color } from '#/color';

// --- [MODELS] --------------------------------------------------------------------------

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    backdrops: Schema.NonEmptyArray(Color),
    stops: Schema.NonEmptyArray(Color),
}) {
    // --- [CONSTRUCTORS]

    static readonly solve = (
        seed: Color,
        {
            backdrops,
            targets,
            gamut = Color.gamuts.sRGB,
            shift = 0,
            view,
        }: { readonly backdrops: Array.NonEmptyReadonlyArray<Color>; readonly targets: Array.NonEmptyReadonlyArray<typeof Color.Contrast.Type>; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts]; readonly shift?: number; readonly view?: Parameters<Color['margin']>[2] },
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
                    Array.map(targets, (level) => color.margin(backdrops, level, view)),
                    Number.Order,
                );
            }),
        );
        const start = Array.min(
            Array.map(backdrops, (backdrop) => backdrop.to(spaces.OKLCH).coords[0] ?? 0),
            Order.mapInput(Number.Order, (lightness: number) => Math.abs(extreme - lightness)),
        );
        return Scale.make({
            backdrops,
            stops: pipe(
                targets,
                Array.map((level) =>
                    Option.getOrElse(
                        Color.solve(tone, (color) => color.meetsMinimum(backdrops, level, view), { start, end: extreme }),
                        () => tone(extreme),
                    ),
                ),
                Array.sortWith(({ coords: [lightness] }) => Math.abs(extreme - (lightness ?? extreme)), Order.flip(Number.Order)),
                Array.dedupeWith((self, that) => self.equals(that)),
            ),
        });
    };

    // --- [OPERATIONS]

    at(level: typeof Color.Contrast.Type): Option.Option<Color> {
        return Array.findFirst(this.stops, (color) => color.meetsMinimum(this.backdrops, level));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
