import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Function, Number, Option, Order, Record, Result, Schema, pipe } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { ViewingConditions } from '#/vision/viewing-conditions';

// --- [TYPES] ---------------------------------------------------------------------------

class ColorScale extends Schema.Class<ColorScale, { readonly brand: unique symbol }>('ColorScale')({ backdrops: Schema.NonEmptyArray(Color), stops: Schema.NonEmptyArray(Color), viewing: Schema.optionalKey(ViewingConditions) }) {
    static readonly solve = (
        seed: Color,
        {
            backdrops,
            targets,
            gamut: name = 'sRGB',
            shift = 0,
            viewing,
        }: { readonly backdrops: Array.NonEmptyReadonlyArray<Color>; readonly targets: Array.NonEmptyReadonlyArray<typeof Color.ContrastRequirement.Type>; readonly gamut?: typeof Color.Gamut.Type | undefined; readonly shift?: number; readonly viewing?: ViewingConditions | undefined },
    ): Result.Result<ColorScale, ColorError> => {
        const view = viewing?.view();
        const { [name]: gamut } = Color.gamuts;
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
        const tone = (lightness: number) => {
            const toneHue = hue === null ? null : constrain(hue + shift * (lightness - (anchor ?? lightness)));
            const toneChroma = share === 0 || toneHue === null ? 0 : share * gamut.oklch.maxChroma([lightness, 0, toneHue]);
            return Color.fromPlain({ space: spaces.OKLCH, coords: toneChroma <= 4e-6 ? [lightness, 0, null] : [lightness, toneChroma, toneHue], alpha: seed.alpha });
        };
        const extreme = Array.max(
            [0, 1],
            Order.mapInput(Number.Order, (end: number) => {
                const color = tone(end);
                return Array.min(
                    Array.map(targets, (requirement) => color.margin(backdrops, { requirement, view })),
                    Number.Order,
                );
            }),
        );
        const start = Array.min(
            backdropLightnesses(backdrops),
            Order.mapInput(Number.Order, (lightness: number) => Math.abs(extreme - lightness)),
        );
        const reached = Array.map(targets, (requirement) =>
            Result.fromOption(
                Color.solve(tone, (color) => color.meetsMinimum(backdrops, { requirement, view }), { start, end: extreme }),
                () => {
                    const closest = tone(extreme);
                    const { measure, required, reached: best } = Option.getOrThrow(closest.weakest(backdrops, { requirement, view }));
                    return ColorError.of({ _tag: 'Unsolved', measure, required, reached: best }, 'scale', undefined, { closest });
                },
            ),
        );
        return Result.map(Result.all(reached), (stops) =>
            ColorScale.make({
                backdrops,
                stops: pipe(
                    stops,
                    Array.sortWith(({ coords: [lightness] }) => Math.abs(extreme - (lightness ?? extreme)), Order.flip(Number.Order)),
                    Array.dedupeWith((self, that) => self.equals(that)),
                ),
                ...(viewing !== undefined && { viewing }),
            }),
        );
    };

    at(requirement: typeof Color.ContrastRequirement.Type): Option.Option<Color> {
        return Array.findFirst(this.stops, (color) => color.meetsMinimum(this.backdrops, { requirement, view: this.viewing?.view() }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const backdropLightnesses = Function.memoize((backdrops: Array.NonEmptyReadonlyArray<Color>): Array.NonEmptyReadonlyArray<number> => Array.map(backdrops, (backdrop) => backdrop.components(spaces.OKLCH)[0]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScale };
