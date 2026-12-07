import { clamp, cvd, interpolate, mat3, visible } from 'color-space/util';
import type { Methods } from 'colorjs.io/fn';
import { Struct } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

interface Vision {
    readonly Deficiency: keyof typeof DEFICIENCIES;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACHADO = {
    protanopia: [
        [1, 0, 0, 0, 1, 0, 0, 0, 1],
        [0.856167, 0.182038, -0.038205, 0.029342, 0.955115, 0.015544, -0.00288, -0.001563, 1.004443],
        [0.734766, 0.334872, -0.069637, 0.05184, 0.919198, 0.028963, -0.004928, -0.004209, 1.009137],
        [0.630323, 0.465641, -0.095964, 0.069181, 0.890046, 0.040773, -0.006308, -0.007724, 1.014032],
        [0.539009, 0.579343, -0.118352, 0.082546, 0.866121, 0.051332, -0.007136, -0.011959, 1.019095],
        [0.458064, 0.679578, -0.137642, 0.092785, 0.846313, 0.060902, -0.007494, -0.016807, 1.024301],
        [0.38545, 0.769005, -0.154455, 0.100526, 0.829802, 0.069673, -0.007442, -0.02219, 1.029632],
        [0.319627, 0.849633, -0.169261, 0.106241, 0.815969, 0.07779, -0.007025, -0.028051, 1.035076],
        [0.259411, 0.923008, -0.18242, 0.110296, 0.80434, 0.085364, -0.006276, -0.034346, 1.040622],
        [0.203876, 0.990338, -0.194214, 0.112975, 0.794542, 0.092483, -0.005222, -0.041043, 1.046265],
        [0.152286, 1.052583, -0.204868, 0.114503, 0.786281, 0.099216, -0.003882, -0.048116, 1.051998],
    ],
    deuteranopia: [
        [1, 0, 0, 0, 1, 0, 0, 0, 1],
        [0.866435, 0.177704, -0.044139, 0.049567, 0.939063, 0.01137, -0.003453, 0.007233, 0.99622],
        [0.760729, 0.319078, -0.079807, 0.090568, 0.889315, 0.020117, -0.006027, 0.013325, 0.992702],
        [0.675425, 0.43385, -0.109275, 0.125303, 0.847755, 0.026942, -0.00795, 0.018572, 0.989378],
        [0.605511, 0.52856, -0.134071, 0.155318, 0.812366, 0.032316, -0.009376, 0.023176, 0.9862],
        [0.547494, 0.607765, -0.155259, 0.181692, 0.781742, 0.036566, -0.01041, 0.027275, 0.983136],
        [0.498864, 0.674741, -0.173604, 0.205199, 0.754872, 0.039929, -0.011131, 0.030969, 0.980162],
        [0.457771, 0.731899, -0.18967, 0.226409, 0.731012, 0.042579, -0.011595, 0.034333, 0.977261],
        [0.422823, 0.781057, -0.203881, 0.245752, 0.709602, 0.044646, -0.011843, 0.037423, 0.974421],
        [0.392952, 0.82361, -0.216562, 0.263559, 0.69021, 0.046232, -0.01191, 0.040281, 0.97163],
        [0.367322, 0.860646, -0.227968, 0.280085, 0.672501, 0.047413, -0.01182, 0.04294, 0.968881],
    ],
} as const;

const THRESHOLDS = { '76': 5, CMC: 5, '2000': 5, HCT: 5, Jz: 0.01, Helmlab: 0.02, OK: 0.04, OK2: 0.04, ITP: 15 } as const satisfies Record<Methods, number>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const machado = (table: readonly (readonly number[])[], [r = 0, g = 0, b = 0]: readonly number[], severity: number): readonly number[] => {
    const position = severity * (table.length - 1);
    const index = Math.min(table.length - 2, Math.floor(position));
    return mat3(interpolate(table[index] ?? [], table[index + 1] ?? [], position - index), r, g, b);
};

const DEFICIENCIES = {
    protanopia: (rgb: readonly number[], severity: number) => machado(MACHADO.protanopia, rgb, severity),
    deuteranopia: (rgb: readonly number[], severity: number) => machado(MACHADO.deuteranopia, rgb, severity),
    tritanopia: (rgb: readonly number[], severity: number) => interpolate(rgb, cvd('lrgb', rgb, 'tritan'), severity),
    achromatopsia: (rgb: readonly number[], severity: number, luminance: number) => interpolate(rgb, [luminance, luminance, luminance], severity),
} as const;

const simulate = (color: Color, deficiency: Vision['Deficiency'], { severity = 1 }: { readonly severity?: number } = {}): Color => {
    const [r = 0, g = 0, b = 0] = DEFICIENCIES[deficiency](
        color.to('srgb-linear').coords.map((value) => value ?? 0),
        Color.clampUnit(severity),
        color.luminance(),
    ).map((value) => clamp(value, 0, 1));
    return Color.of('srgb-linear', [r, g, b], color.alpha).to(color.space);
};

const confusable = (a: Color, b: Color, { deficiency, severity = 1, method = '2000', threshold = THRESHOLDS[method] }: { readonly deficiency?: Vision['Deficiency']; readonly severity?: number; readonly method?: Methods; readonly threshold?: number } = {}): boolean =>
    (deficiency === undefined ? Struct.keys(Struct.omit(DEFICIENCIES, ['achromatopsia'])) : [deficiency]).some((target) => simulate(a, target, { severity }).deltaE(simulate(b, target, { severity }), method) <= threshold);

const isVisible = (color: Color): boolean =>
    visible(
        'xyz',
        color.to('xyz-d65').coords.map((value) => (value ?? 0) * 100),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Vision = { simulate, confusable, isVisible } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision };
