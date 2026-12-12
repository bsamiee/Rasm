import type { ColorSpace } from 'colorjs.io/fn';
import { Array, Function, Number, Option, Record, Result } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { ColorScheme } from '#/theme/scheme';
import type { ViewingConditions } from '#/vision/viewing-conditions';

// --- [TYPES] ---------------------------------------------------------------------------

type MaterialOptions = {
    readonly scheme: ColorScheme;
    readonly backdrops: Array.NonEmptyReadonlyArray<Color>;
    readonly level?: typeof Color.Contrast.Type | undefined;
    readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] | undefined;
    readonly viewing?: ViewingConditions | undefined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveLevel = (scheme: ColorScheme, level?: typeof Color.Contrast.Type): typeof Color.Contrast.Type => level ?? Option.getOrElse(scheme.level('muted'), () => Color.levels.text);

const fitGamut = (color: Color, space: ColorSpace): Color => (color.inGamut(space) ? color.to(space) : color.toGamut({ space }));

const compositeAll = (stops: Array.NonEmptyReadonlyArray<Color>, backdrops: Array.NonEmptyReadonlyArray<Color>, alpha: number): Array.NonEmptyReadonlyArray<Color> => Array.flatMap(stops, (stop) => Array.map(backdrops, (backdrop) => stop.withAlpha(alpha).compositeOver(backdrop)));

const solveOverlay = ({
    stops,
    backdrops,
    inks,
    level,
    view,
    subject,
}: {
    readonly stops: Array.NonEmptyReadonlyArray<Color>;
    readonly backdrops: Array.NonEmptyReadonlyArray<Color>;
    readonly inks: Array.NonEmptyReadonlyArray<Color>;
    readonly level: typeof Color.Contrast.Type;
    readonly view: (color: Color) => Color;
    readonly subject: string;
}): Result.Result<number, ColorError> =>
    Result.fromOption(
        Color.solve(
            Function.identity,
            (alpha) => {
                const surfaces = compositeAll(stops, backdrops, alpha);
                return inks.every((ink) => ink.meetsMinimum(surfaces, level, view));
            },
            { start: 0, end: 1 },
        ),
        () => {
            const surfaces = compositeAll(stops, backdrops, 1);
            return ColorError.of({ _tag: 'Unsolved', residual: Number.ReducerMax.combineAll(Array.map(inks, (ink) => ink.shortfall(surfaces, level, view))) }, subject);
        },
    );

const Material = {
    glass: ({ scheme, backdrops, level, tintStops = [0.5, 0], gamut, viewing }: MaterialOptions & { readonly tintStops?: readonly [number, number] | undefined }) => {
        const space = gamut?.space ?? scheme.gamut;
        const targetLevel = resolveLevel(scheme, level);
        const white = Color.of(space, [1, 1, 1]);
        const solveMode = (mode: 'light' | 'dark') => {
            const roles = scheme[mode];
            const conditions = viewing ?? scheme.viewing[mode];
            const { opaque, raised, ink, inkMuted, ring } = Record.map({ opaque: roles.canvas, raised: roles.elevated, ink: roles.foreground, inkMuted: roles.muted, ring: roles.accent }, (color) => fitGamut(color, space));
            const startBase = fitGamut(opaque.mix(raised, { ratio: Color.clampUnit(tintStops[0]) }), space);
            const endBase = fitGamut(opaque.mix(raised, { ratio: Color.clampUnit(tintStops[1]) }), space);
            const specularStep = Number.min(4 * scheme.distinction, opaque.deltaE(white, 'OK') / 2);
            return Result.map(solveOverlay({ stops: [startBase, endBase], backdrops, inks: [ink, inkMuted, ring], level: targetLevel, view: conditions.view(), subject: `glass ${mode}` }), (alpha) => ({
                start: startBase.withAlpha(alpha),
                end: endBase.withAlpha(alpha),
                opaque,
                hairline: conditions.wash(ink, 2 * scheme.distinction, compositeAll([startBase, endBase], backdrops, alpha)),
                specular: conditions.wash(white, specularStep, [opaque]),
                ink,
                inkMuted,
                ring,
            }));
        };
        return Result.all({ light: solveMode('light'), dark: solveMode('dark') });
    },
    scrim: ({ scheme, backdrops, level, gamut, viewing, mode = 'dark' }: MaterialOptions & { readonly mode?: 'light' | 'dark' | undefined }) => {
        const space = gamut?.space ?? scheme.gamut;
        const roles = scheme[mode];
        const conditions = viewing ?? scheme.viewing[mode];
        const { opaque, ink, inkMuted } = Record.map({ opaque: roles.canvas, ink: roles.foreground, inkMuted: roles.muted }, (color) => fitGamut(color, space));
        return Result.map(solveOverlay({ stops: [opaque], backdrops, inks: [ink, inkMuted], level: resolveLevel(scheme, level), view: conditions.view(), subject: `scrim ${mode}` }), (alpha) => ({
            fill: opaque.withAlpha(alpha),
            opaque,
            ink,
            inkMuted,
        }));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Material };
