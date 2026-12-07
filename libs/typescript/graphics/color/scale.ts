import type { Algorithms, Methods } from 'colorjs.io/fn';
import { Array, Number, Option, Order, Schema } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';

// --- [MODELS] --------------------------------------------------------------------------

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    stops: Schema.NonEmptyArray(Schema.Struct({ key: Schema.String, color: Color })),
}) {
    // --- [CONSTRUCTORS]

    static readonly tonal = (
        seed: Color,
        {
            steps = [50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950],
            gamut = 'srgb',
            space = gamut,
            lightness = { minimum: 0.14, maximum: 0.98 },
        }: { readonly steps?: Array.NonEmptyReadonlyArray<number>; readonly gamut?: Gamut['Name']; readonly space?: Color['space']; readonly lightness?: { readonly minimum: number; readonly maximum: number } } = {},
    ): Scale => {
        const [, chroma, hue] = seed.to('oklch').coords;
        const [lowest, highest] = [Array.min(steps, Number.Order), Array.max(steps, Number.Order)];
        return Scale.make({
            stops: Array.map(steps, (step) => {
                const level = lightness.maximum - Option.getOrElse(Number.divide(step - lowest, highest - lowest), () => 0.5) * (lightness.maximum - lightness.minimum);
                const color = Gamut.map(Color.of('oklch', [level, Math.min(chroma ?? 0, hue === null ? 0 : Gamut.maxChroma(level, hue, gamut)), hue], seed.alpha), { space: gamut });
                return { key: `${step}`, color: color.to(space) };
            }),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (stops: Array.NonEmptyReadonlyArray<Color>, count: number, options?: Mix['Interpolation']): readonly Color[] => {
        const total = Math.max(1, Math.floor(count));
        return Array.makeBy(total, (i) => Option.getOrElse(Number.divide(i, total - 1), () => 0.5)).map(Mix.interpolate(stops, options));
    };

    static readonly nearest = (
        candidates: Array.NonEmptyReadonlyArray<Color>,
        target: Color,
        { method = '2000', background, minContrast = 0, algorithm = 'WCAG21' }: { readonly method?: Methods; readonly background?: Color | undefined; readonly minContrast?: number | undefined; readonly algorithm?: Algorithms } = {},
    ) => {
        const effective = Mix.compositeOver(target, background);
        return Array.sortWith(
            Array.map(candidates, (color, index) => {
                const contrast = background === undefined ? Number.Number.POSITIVE_INFINITY : Math.abs(Contrast.measure(color, background, algorithm));
                return { color, index, distance: effective.deltaE(color, method), contrast, passes: contrast >= Math.abs(minContrast) };
            }),
            ({ passes, distance, contrast }) => [!passes, passes ? distance : -contrast] as const,
            Order.Tuple([Order.Boolean, Number.Order]),
        );
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
