import { spaces } from 'colorjs.io/fn';
import { Array, Number, Option, Schema } from 'effect';
import { Color } from '#/color';

// --- [MODELS] --------------------------------------------------------------------------

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    stops: Schema.NonEmptyArray(Schema.Struct({ step: Schema.Finite, color: Color })),
}) {
    // --- [CONSTRUCTORS]

    static readonly tonal = (
        seed: Color,
        {
            steps = [50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950],
            gamut = spaces.sRGB,
            space = gamut,
            lightness = { minimum: 0.14, maximum: 0.98 },
        }: { readonly steps?: Array.NonEmptyReadonlyArray<number>; readonly gamut?: Color['space']; readonly space?: Color['space']; readonly lightness?: { readonly minimum: number; readonly maximum: number } } = {},
    ): Scale => {
        const [lowest, highest] = [Array.min(steps, Number.Order), Array.max(steps, Number.Order)];
        return Scale.make({
            stops: Array.map(steps, (step) => ({ step, color: seed.withLightness(lightness.maximum - Option.getOrElse(Number.divide(step - lowest, highest - lowest), () => 0.5) * (lightness.maximum - lightness.minimum), gamut).to(space) })),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (stops: Array.NonEmptyReadonlyArray<Color>, count: number, { gamut = spaces.sRGB, ...options }: NonNullable<Parameters<typeof Color.interpolate>[1]> & { readonly gamut?: Color['space'] } = {}): Array.NonEmptyReadonlyArray<Color> => {
        const at = Color.interpolate(stops, options);
        return Array.makeBy(Math.floor(count), (index) => {
            const color = at(Number.divide(index, Math.floor(count) - 1).pipe(Option.getOrElse(() => 0.5)));
            return color.withLightness(color.to(spaces.OKLCH).coords[0] ?? 0, gamut);
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
