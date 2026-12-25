import { Array, Number, Option, Record, Result } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { ColorScheme } from '#/theme/scheme';
import type { ViewingConditions } from '#/vision/viewing-conditions';

// --- [TYPES] ---------------------------------------------------------------------------

type MaterialOptions = { readonly scheme: ColorScheme; readonly backdrops: Array.NonEmptyReadonlyArray<Color>; readonly level?: typeof Color.Contrast.Type | undefined; readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] | undefined; readonly viewing?: ViewingConditions | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const material = ({ scheme, gamut, viewing, backdrops, level = Option.getOrElse(scheme.level('muted'), () => Color.levels.text) }: MaterialOptions, mode: keyof ColorScheme['viewing']) => {
    const space = gamut?.space ?? scheme.gamut;
    const { colors } = scheme;
    const conditions = viewing ?? scheme.viewing[mode];
    const view = conditions.view();
    const fit = (color: Color) => (color.inGamut(space) ? color.to(space) : color.toGamut({ space }));
    const base = Record.map({ opaque: colors.canvas, ink: colors['neutral-text'], inkMuted: colors.muted }, (pair) => fit(pair[mode]));
    return {
        space,
        colors,
        conditions,
        base,
        fit,
        solve(stops: Array.NonEmptyReadonlyArray<Color>, inks: Array.NonEmptyReadonlyArray<Color>, subject: string) {
            const overlay = (alpha: number) => ({
                alpha,
                surfaces: Array.flatMap(stops, (stop) => {
                    const layer = stop.withAlpha(alpha);
                    return Array.map(backdrops, (backdrop) => layer.compositeOver(backdrop));
                }),
            });
            const opaque = overlay(1);
            return Result.fromOption(
                Color.solve(
                    (alpha) => (alpha === opaque.alpha ? opaque : overlay(alpha)),
                    ({ surfaces }) => inks.every((ink) => ink.meetsMinimum(surfaces, level, view)),
                    { start: 0, end: opaque.alpha },
                ),
                () => ColorError.of({ _tag: 'Unsolved', residual: Number.ReducerMax.combineAll(inks.map((ink) => ink.shortfall(opaque.surfaces, level, view))) }, `${subject} ${mode}`),
            );
        },
    };
};

const Material = {
    glass: ({ tintStops = [0.5, 0], ...options }: MaterialOptions & { readonly tintStops?: readonly [number, number] | undefined }) =>
        Result.all(
            Record.map(options.scheme.viewing, (_, mode) => {
                const { space, colors, conditions, base, fit, solve } = material(options, mode);
                const { opaque, ink, inkMuted } = base;
                const white = Color.of(space, [1, 1, 1]);
                const raised = fit(colors.elevated[mode]);
                const ring = fit(colors['accent-text'][mode]);
                const tint = (ratio: number) => fit(opaque.mix(raised, { ratio: Color.clampUnit(ratio) }));
                const startBase = tint(tintStops[0]);
                const endBase = tint(tintStops[1]);
                const { distinction } = options.scheme;
                return Result.map(solve([startBase, endBase], [ink, inkMuted, ring], 'glass'), ({ alpha, surfaces }) => ({
                    start: startBase.withAlpha(alpha),
                    end: endBase.withAlpha(alpha),
                    ...base,
                    hairline: conditions.tint(ink, 2 * distinction, surfaces),
                    specular: conditions.tint(white, Number.min(4 * distinction, opaque.deltaE(white, 'OK') / 2), [opaque]),
                    ring,
                }));
            }),
        ),
    scrim: ({ mode = 'dark', ...options }: MaterialOptions & { readonly mode?: keyof ColorScheme['viewing'] | undefined }) => {
        const { base, solve } = material(options, mode);
        return Result.map(solve([base.opaque], [base.ink, base.inkMuted], 'scrim'), ({ alpha }) => ({ fill: base.opaque.withAlpha(alpha), ...base }));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Material };
