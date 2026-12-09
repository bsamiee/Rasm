import { type ColorSpace, spaces } from 'colorjs.io/fn';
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
        const tone = (lightness: number) => {
            const toneHue = hue === null ? null : constrain(hue + shift * (lightness - (anchor ?? lightness)));
            const toneChroma = share === 0 || toneHue === null ? 0 : share * gamutMaxChroma({ lightness, hue: toneHue, gamut: gamut.space, high: gamut.oklch.oogChroma });
            return toneChroma <= 4e-6 ? Color.fromPlain({ space: spaces.OKLCH, coords: [lightness, 0, null], alpha: seed.alpha }) : Color.fromPlain({ space: spaces.OKLCH, coords: [lightness, toneChroma, toneHue], alpha: seed.alpha });
        };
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
            backdropLightnesses(backdrops),
            Order.mapInput(Number.Order, (lightness: number) => Math.abs(extreme - lightness)),
        );
        const rawStops = Array.map(targets, (level) =>
            Option.getOrElse(
                Color.solve(tone, (color) => color.meetsMinimum(backdrops, level, view), { start, end: extreme }),
                () => tone(extreme),
            ),
        );
        return Scale.make({
            backdrops,
            stops:
                targets.length === 1
                    ? rawStops
                    : pipe(
                          rawStops,
                          Array.sortWith(({ coords: [lightness] }) => Math.abs(extreme - (lightness ?? extreme)), Order.flip(Number.Order)),
                          Array.dedupeWith((self, that) => self.equals(that)),
                      ),
        });
    };

    // --- [QUERIES]

    at(level: typeof Color.Contrast.Type): Option.Option<Color> {
        return Array.findFirst(this.stops, (color) => color.meetsMinimum(this.backdrops, level));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const backdropLightnesses = Function.memoize((backdrops: Array.NonEmptyReadonlyArray<Color>): Array.NonEmptyReadonlyArray<number> => Array.map(backdrops, (backdrop) => backdrop.to(spaces.OKLCH).coords[0] ?? 0));

const gamutMaxChroma = ({ lightness, hue, gamut, low = 0, high, steps = 20 }: { readonly lightness: number; readonly hue: number; readonly gamut: ColorSpace; readonly low?: number; readonly high: number; readonly steps?: number }): number => {
    const mid = (low + high) / 2;
    const inRange = gamut.inGamut(spaces.OKLCH.to(gamut, [lightness, mid, hue]), { epsilon: 0 });
    const nextLow = inRange ? mid : low;
    const nextHigh = inRange ? high : mid;
    return steps <= 1 ? nextLow : gamutMaxChroma({ lightness, hue, gamut, low: nextLow, high: nextHigh, steps: steps - 1 });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
