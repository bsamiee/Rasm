import { Array, Number, Option, Order, Schema } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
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
        const minStep = Array.min(steps, Number.Order);
        const span = Array.max(steps, Number.Order) - minStep;

        return Scale.make({
            stops: Array.map(steps, (step) => {
                const ratio = Number.divide(step - minStep, span).pipe(Option.getOrElse(() => 0.5));
                const lightness = maxL - ratio * (maxL - minL);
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
    ): readonly Color[] => {
        const total = Math.max(1, Math.floor(count));
        const points = total === 1 ? [0.5] : Array.makeBy(total, (index) => index / (total - 1));
        return points.map(Mix.interpolate(stops, options));
    };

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
        const maxDeltaE = options?.maxDeltaE ?? Number.Number.POSITIVE_INFINITY;
        return candidates
            .map((color) => ({ color, distance: target.deltaE(color, method) }))
            .filter(({ distance }) => distance <= maxDeltaE)
            .toSorted(Order.mapInput(Number.Order, ({ distance }) => distance))
            .slice(0, count)
            .map(({ color }) => color);
    };

    static readonly match = (
        palette: Array.NonEmptyReadonlyArray<Color>,
        target: Color,
        options?: {
            readonly method?: (typeof Color.DeltaEMethod)['Type'];
            readonly background?: Color;
            readonly minContrast?: number;
            readonly algorithm?: 'wcag' | 'apca';
        },
    ): { readonly color: Color; readonly index: number } => {
        const method = options?.method ?? '2000';
        const algorithm = options?.algorithm ?? 'wcag';
        const background = options?.background;
        const minContrast = options?.minContrast;
        const effective = background === undefined ? target : Mix.compositeOver(target, background);
        const indexed = Array.map(palette, (color, index) => ({ color, index }));
        const closest = (pool: Array.NonEmptyReadonlyArray<{ readonly color: Color; readonly index: number }>) =>
            Array.min(
                pool,
                Order.mapInput(Number.Order, ({ color }) => effective.deltaE(color, method)),
            );
        return Option.match(Option.all({ background: Option.fromUndefinedOr(background), minContrast: Option.fromUndefinedOr(minContrast) }), {
            onNone: () => closest(indexed),
            onSome: ({ background: bg, minContrast: threshold }) => {
                const required = Math.abs(threshold);
                const passing = indexed.filter(({ color }) => Math.abs(Contrast.measure(color, bg, algorithm)) >= required);
                return Array.isReadonlyArrayNonEmpty(passing)
                    ? closest(passing)
                    : Array.max(
                          indexed,
                          Order.mapInput(Number.Order, ({ color }) => Math.abs(Contrast.measure(color, bg, algorithm))),
                      );
            },
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scale };
