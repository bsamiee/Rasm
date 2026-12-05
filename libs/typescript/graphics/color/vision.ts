import { cvd, visible } from 'color-space/util';
import { filterDeficiencyDeuter, filterDeficiencyProt, filterDeficiencyTrit, modeRgb, useMode } from 'culori/fn';
import { Number as EffectNumber, Schema, Struct } from 'effect';
import { Color } from '#/color';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DICHROMACIES = {
    protanopia: { full: 'protan', partial: filterDeficiencyProt },
    deuteranopia: { full: 'deutan', partial: filterDeficiencyDeuter },
    tritanopia: { full: 'tritan', partial: filterDeficiencyTrit },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Deficiency = Schema.Literals([...Struct.keys(DICHROMACIES), 'achromatopsia']);

// --- [OPERATIONS] ----------------------------------------------------------------------

let culoriRegistered = false;

const ensureCulori = () => {
    if (culoriRegistered) {
        return;
    }
    useMode(modeRgb);
    culoriRegistered = true;
};

const clampUnit = EffectNumber.clamp({ minimum: 0, maximum: 1 });

const isVisible = (color: Color): boolean => {
    const xyz = color.to('xyz-d65');
    return visible('xyz', [(xyz.coords[0] ?? 0) * 100, (xyz.coords[1] ?? 0) * 100, (xyz.coords[2] ?? 0) * 100]);
};

const simulate = (color: Color, deficiency: (typeof Deficiency)['Type'], options?: { readonly severity?: number }): Color => {
    const severity = clampUnit(options?.severity ?? 1);
    if (severity === 0) {
        return color;
    }
    if (deficiency === 'achromatopsia') {
        const linear = color.to('srgb-linear');
        const lum = clampUnit(color.luminance());
        const [r, g, b] = [linear.coords[0] ?? 0, linear.coords[1] ?? 0, linear.coords[2] ?? 0];
        return Color.of('srgb-linear', [r + (lum - r) * severity, g + (lum - g) * severity, b + (lum - b) * severity], color.alpha).to(color.space);
    }
    if (severity >= 1) {
        const linear = color.to('srgb-linear');
        const out = cvd('lrgb', [linear.coords[0] ?? 0, linear.coords[1] ?? 0, linear.coords[2] ?? 0], DICHROMACIES[deficiency].full);
        return Color.of('srgb-linear', [out[0] ?? 0, out[1] ?? 0, out[2] ?? 0], color.alpha).to(color.space);
    }
    ensureCulori();
    const srgb = color.to('srgb');
    const out = DICHROMACIES[deficiency].partial(severity)({
        mode: 'rgb',
        r: srgb.coords[0] ?? 0,
        g: srgb.coords[1] ?? 0,
        b: srgb.coords[2] ?? 0,
    });
    return Color.of('srgb', [out.r, out.g, out.b], color.alpha).to(color.space);
};

const confusable = (
    a: Color,
    b: Color,
    options?: {
        readonly deficiency?: (typeof Deficiency)['Type'];
        readonly severity?: number;
        readonly threshold?: number;
        readonly method?: (typeof Color.DeltaEMethod)['Type'];
    },
): boolean => {
    const method = options?.method ?? '2000';
    const threshold = options?.threshold ?? (method === 'OK' || method === 'OK2' ? 0.04 : 5);
    const severity = options?.severity ?? 1;
    const targets = options?.deficiency === undefined ? Struct.keys(DICHROMACIES) : [options.deficiency];
    return targets.some((deficiency) => simulate(a, deficiency, { severity }).deltaE(simulate(b, deficiency, { severity }), method) <= threshold);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Vision = {
    Deficiency,
    isVisible,
    simulate,
    confusable,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision };
