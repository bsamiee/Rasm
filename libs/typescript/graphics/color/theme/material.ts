import { Array, Number, Option, Order, Record, Result, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { AdaptiveColor } from '#/theme/adaptive';
import type { ColorScheme } from '#/theme/scheme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const material = (
    scheme: ColorScheme,
    {
        backdrops,
        mixRatios = [0.5, 0],
        legible = ['neutral-text', 'muted', 'accent-text'],
        requirement = Option.getOrElse(scheme.requirement('muted'), () => Color.contrastRequirements.text),
        viewing = scheme.viewing,
    }: {
        readonly backdrops: Array.NonEmptyReadonlyArray<Color>;
        readonly mixRatios?: Array.NonEmptyReadonlyArray<number> | undefined;
        readonly legible?: Array.NonEmptyReadonlyArray<(typeof ColorScheme.Token)['Type']> | undefined;
        readonly requirement?: typeof Color.ContrastRequirement.Type | undefined;
        readonly viewing?: ColorScheme['viewing'] | undefined;
    },
) =>
    Result.map(
        Result.all(
            Record.map(viewing, (conditions, mode) => {
                const { canvas, elevated, 'neutral-text': ink } = Record.map(Struct.pick(scheme.colors, ['canvas', 'elevated', 'neutral-text']), (pair) => pair[mode]);
                const view = conditions.view();
                const inks = legible.map((token) => scheme.colors[token][mode]);
                const fills = Array.map(mixRatios, (ratio) => canvas.mix(elevated, { ratio }).to(Color.gamuts[scheme.gamut].space));
                const compositeAt = (alpha: number) => ({ alpha, surfaces: Array.flatMap(fills, (fill) => Array.map(backdrops, (backdrop) => fill.withAlpha(alpha).compositeOver(backdrop))) });
                return Color.solve(compositeAt, ({ surfaces }) => inks.every((color) => color.meetsMinimum(surfaces, { requirement, view })), { start: 0, end: 1 }).pipe(
                    Result.fromOption(() => {
                        const { token, measure, required, reached } = Array.min(
                            Array.map(legible, (name) => ({ token: name, ...Option.getOrThrow(scheme.colors[name][mode].weakest(compositeAt(1).surfaces, { requirement, view })) })),
                            Order.mapInput(Number.Order, (reading) => reading.reached / reading.required),
                        );
                        return ColorError.of({ _tag: 'Unsolved', measure, required, reached }, `${mode} ${token} on material`);
                    }),
                    Result.map(({ alpha, surfaces }) => ({ fills: Array.map(fills, (fill) => fill.withAlpha(alpha)), hairline: conditions.tint(ink, 2 * scheme.distinction, surfaces), specular: conditions.tint(Color.white, Math.min(4 * scheme.distinction, canvas.deltaE(Color.white, 'OK') / 2), [canvas]) })),
                );
            }),
        ),
        ({ light, dark }) => ({ fills: Array.zipWith(light.fills, dark.fills, AdaptiveColor.of), hairline: AdaptiveColor.of(light.hairline, dark.hairline), specular: AdaptiveColor.of(light.specular, dark.specular) }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { material };
