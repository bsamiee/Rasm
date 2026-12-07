import { Array, Number, Option, Order, Schema } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import type { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type DeltaEMethod = NonNullable<Parameters<Color['deltaE']>[1]>;

// --- [MODELS] --------------------------------------------------------------------------

class Stop extends Schema.Opaque<Stop>()(Schema.Struct({ key: Schema.String, color: Color })) {}

class Scale extends Schema.Class<Scale, { readonly brand: unique symbol }>('Scale')({
    stops: Schema.NonEmptyArray(Stop),
}) {
    // --- [SCHEMAS]

    static readonly Stop = Stop;

    // --- [CONSTRUCTORS]

    static readonly tonal = (seed: Color, options?: { readonly steps?: Array.NonEmptyReadonlyArray<number>; readonly gamut?: Space['GamutId']; readonly space?: Color['space']; readonly minLightness?: number; readonly maxLightness?: number }): Scale => {
        const steps = options?.steps ?? ([50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950] as const);
        const targetGamut = options?.gamut ?? 'srgb';
        const outputSpace = options?.space ?? targetGamut;
        const [minL, maxL] = [options?.minLightness ?? 0.14, options?.maxLightness ?? 0.98];
        const [, rawChroma, hue] = seed.to('oklch').coords;
        const [baseChroma, minStep] = [rawChroma ?? 0, Array.min(steps, Number.Order)];
        const span = Array.max(steps, Number.Order) - minStep;
        return Scale.make({
            stops: Array.map(steps, (step) => {
                const ratio = Option.getOrElse(Number.divide(step - minStep, span), () => 0.5);
                const lightness = maxL - ratio * (maxL - minL);
                const chroma = Math.min(baseChroma, hue === null ? 0 : Gamut.maxChroma(lightness, hue, targetGamut));
                const mapped = Gamut.map(Color.of('oklch', [lightness, chroma, hue], seed.alpha), { space: targetGamut, method: 'css' });
                return Stop.make({ key: `${step}`, color: outputSpace === targetGamut ? mapped : mapped.to(outputSpace) });
            }),
        });
    };

    // --- [OPERATIONS]

    static readonly gradient = (stops: Array.NonEmptyReadonlyArray<Color>, count: number, options?: { readonly space?: Mix['InterpolationSpace']; readonly spline?: Mix['Spline'] }): readonly Color[] => {
        const total = Math.max(1, Math.floor(count));
        const points = total === 1 ? [0.5] : Array.makeBy(total, (i) => i / (total - 1));
        return points.map(Mix.interpolate(stops, options));
    };

    static readonly nearest = (candidates: Array.NonEmptyReadonlyArray<Color>, target: Color, options?: { readonly count?: number; readonly maxDeltaE?: number; readonly method?: DeltaEMethod }): readonly Color[] => {
        const [count, method, maxDeltaE] = [Math.max(1, Math.floor(options?.count ?? 1)), options?.method ?? '2000', options?.maxDeltaE ?? Number.Number.POSITIVE_INFINITY];
        return candidates
            .map((color) => ({ color, distance: target.deltaE(color, method) }))
            .filter(({ distance }) => distance <= maxDeltaE)
            .toSorted(Order.mapInput(Number.Order, ({ distance }) => distance))
            .slice(0, count)
            .map(({ color }) => color);
    };

    static readonly match = (palette: Array.NonEmptyReadonlyArray<Color>, target: Color, options?: { readonly method?: DeltaEMethod; readonly background?: Color; readonly minContrast?: number; readonly algorithm?: 'wcag' | 'apca' }): { readonly color: Color; readonly index: number } => {
        const [method, algorithm, background, minContrast] = [options?.method ?? '2000', options?.algorithm ?? 'wcag', options?.background, options?.minContrast];
        const effective = background === undefined ? target : Mix.compositeOver(target, background);
        const closest = (pool: Array.NonEmptyReadonlyArray<{ readonly color: Color; readonly index: number }>) => {
            const { color, index } = Array.min(
                Array.map(pool, ({ color: c, index: i }) => ({ color: c, index: i, distance: effective.deltaE(c, method) })),
                Order.mapInput(Number.Order, ({ distance }) => distance),
            );
            return { color, index };
        };
        return Option.match(Option.all({ background: Option.fromUndefinedOr(background), minContrast: Option.fromUndefinedOr(minContrast) }), {
            onNone: () => closest(Array.map(palette, (color, index) => ({ color, index }))),
            onSome: ({ background: bg, minContrast: threshold }) => {
                const measured = Array.map(palette, (color, index) => ({ color, index, contrast: Math.abs(Contrast.measure(color, bg, algorithm)) }));
                return Array.match(
                    measured.filter(({ contrast }) => contrast >= Math.abs(threshold)),
                    {
                        onNonEmpty: closest,
                        onEmpty: () => {
                            const { color, index } = Array.max(
                                measured,
                                Order.mapInput(Number.Order, ({ contrast }) => contrast),
                            );
                            return { color, index };
                        },
                    },
                );
            },
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
