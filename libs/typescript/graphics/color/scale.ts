import { samples as culoriSamples } from 'culori/fn';
import { Array, Number as EffectNumber, Order, Schema } from 'effect';
import { Color } from '#/color';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import type { Space } from '#/space';

// --- [MODELS] --------------------------------------------------------------------------

class Stop extends Schema.Opaque<Stop>()(
    Schema.Struct({
        key: Schema.String,
        color: Color,
    }),
) {}

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    stops: Schema.NonEmptyArray(Stop),
}) {
    // --- [SCHEMAS]

    static readonly Stop = Stop;

    // --- [CONSTRUCTORS]

    static readonly tonal = (
        seed: Color,
        options?: {
            readonly steps?: Array.NonEmptyReadonlyArray<number>;
            readonly gamut?: (typeof Space.GamutId)['Type'];
            readonly space?: (typeof Space.Id)['Type'];
            readonly minLightness?: number;
            readonly maxLightness?: number;
        },
    ): Scale => {
        const steps = options?.steps ?? ([50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950] as const);
        const targetGamut = options?.gamut ?? 'srgb';
        const outputSpace = options?.space ?? targetGamut;
        const minL = options?.minLightness ?? 0.14;
        const maxL = options?.maxLightness ?? 0.98;
        const [, rawChroma, hue] = seed.to('oklch').coords;
        const baseChroma = rawChroma ?? 0;
        const minStep = Array.min(steps, EffectNumber.Order);
        const span = Array.max(steps, EffectNumber.Order) - minStep;

        return Scale.make({
            stops: Array.map(steps, (step) => {
                const lightness = maxL - (span === 0 ? 0.5 : (step - minStep) / span) * (maxL - minL);
                const chroma = Math.min(baseChroma, hue === null ? 0 : Gamut.maxChroma(lightness, hue, targetGamut));
                const mapped = Gamut.map(Color.of('oklch', [lightness, chroma, hue], seed.alpha), { space: targetGamut, method: 'css' });
                return Stop.make({
                    key: `${step}`,
                    color: outputSpace === targetGamut ? mapped : mapped.to(outputSpace),
                });
            }),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (
        stops: Array.NonEmptyReadonlyArray<Color>,
        count: number,
        options?: {
            readonly space?: (typeof Mix.InterpolationSpace)['Type'];
            readonly spline?: (typeof Mix.Spline)['Type'];
        },
    ): readonly Color[] => culoriSamples(Math.max(1, Math.floor(count))).map(Mix.interpolate(stops, options));

    static readonly nearest = (
        candidates: Array.NonEmptyReadonlyArray<Color>,
        target: Color,
        options?: {
            readonly count?: number;
            readonly maxDeltaE?: number;
            readonly method?: (typeof Color.DeltaEMethod)['Type'];
        },
    ): readonly Color[] => {
        const count = Math.max(1, Math.floor(options?.count ?? 1));
        const method = options?.method ?? '2000';
        const maxDeltaE = options?.maxDeltaE ?? Number.POSITIVE_INFINITY;
        return candidates
            .map((color) => ({ color, distance: target.deltaE(color, method) }))
            .filter(({ distance }) => distance <= maxDeltaE)
            .toSorted(Order.mapInput(EffectNumber.Order, ({ distance }) => distance))
            .slice(0, count)
            .map(({ color }) => color);
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
