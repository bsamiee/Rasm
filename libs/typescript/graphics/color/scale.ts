import { samples } from 'culori/fn';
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
            gamut = 'srgb',
            space = gamut,
            lightness = { minimum: 0.14, maximum: 0.98 },
        }: { readonly steps?: Array.NonEmptyReadonlyArray<number>; readonly gamut?: Color['space']; readonly space?: Color['space']; readonly lightness?: { readonly minimum: number; readonly maximum: number } } = {},
    ): Scale => {
        const [, chroma, hue] = seed.to('oklch').coords;
        const [lowest, highest] = [Array.min(steps, Number.Order), Array.max(steps, Number.Order)];
        return Scale.make({
            stops: Array.map(steps, (step) => ({
                step,
                color: Color.of('oklch', [lightness.maximum - Option.getOrElse(Number.divide(step - lowest, highest - lowest), () => 0.5) * (lightness.maximum - lightness.minimum), chroma ?? 0, hue], seed.alpha)
                    .toGamut({ space: gamut, method: 'lightness' })
                    .to(space),
            })),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (stops: Array.NonEmptyReadonlyArray<Color>, count: number, options?: Parameters<typeof Color.interpolate>[1]): readonly Color[] => samples(Math.floor(count)).map(Color.interpolate(stops, options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
