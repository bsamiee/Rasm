import { Color } from '@rasm/color/color';
import { Contrast } from '@rasm/color/contrast';
import { Gamut } from '@rasm/color/gamut';
import { Mix } from '@rasm/color/mix';
import { Scale } from '@rasm/color/scale';
import { Array, Function, Match, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface QuantizeOptions {
    readonly background?: Color | undefined;
    readonly minContrast?: number | undefined;
}

type DepthValue = (typeof Depth)['Type'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ANSI_16_RGB: Array.NonEmptyReadonlyArray<readonly [number, number, number]> = [
    [0, 0, 0],
    [128, 0, 0],
    [0, 128, 0],
    [128, 128, 0],
    [0, 0, 128],
    [128, 0, 128],
    [0, 128, 128],
    [192, 192, 192],
    [128, 128, 128],
    [255, 0, 0],
    [0, 255, 0],
    [255, 255, 0],
    [0, 0, 255],
    [255, 0, 255],
    [0, 255, 255],
    [255, 255, 255],
];

const CUBE_LEVELS = [0, 95, 135, 175, 215, 255] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Depth = Schema.Literals(['none', 'ansi16', 'ansi256', 'truecolor']);
const PaletteIndex = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 255 }));

class Quantized extends Schema.Opaque<Quantized>()(
    Schema.Struct({
        depth: Depth,
        color: Color,
        hex: Schema.String,
        index: Schema.optionalKey(PaletteIndex),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rgbColor = (r: number, g: number, b: number): Color => Color.of('srgb', [r / 255, g / 255, b / 255]);

const ansi16 = Function.memoize((rgb: typeof ANSI_16_RGB): Array.NonEmptyReadonlyArray<Color> => Array.map(rgb, ([r, g, b]) => rgbColor(r, g, b)));

const ansi256 = Function.memoize((levels: typeof CUBE_LEVELS): Array.NonEmptyReadonlyArray<Color> => [
    ...ansi16(ANSI_16_RGB),
    ...Array.makeBy(216, (offset) => rgbColor(levels[Math.floor(offset / 36)] ?? 0, levels[Math.floor((offset % 36) / 6)] ?? 0, levels[offset % 6] ?? 0)),
    ...Array.makeBy(24, (step) => {
        const level = 8 + step * 10;
        return rgbColor(level, level, level);
    }),
]);

const resolveEffective = (color: Color, background?: Color): Color => (background === undefined ? color.withAlpha(1) : Mix.compositeOver(color, background));

const quantizeTruecolor = (color: Color, options?: QuantizeOptions): Quantized => {
    const mapped = Gamut.map(resolveEffective(color, options?.background), { space: 'srgb', method: 'css' });
    const resolved = options?.background !== undefined && options.minContrast !== undefined ? Contrast.ensure(mapped, options.background, { target: options.minContrast, algorithm: 'wcag', space: 'srgb' }) : mapped;
    return Quantized.make({ depth: 'truecolor', color: resolved, hex: resolved.toHex({ collapse: false }) });
};

const quantizeIndexed = (color: Color, depth: 'ansi16' | 'ansi256', palette: Array.NonEmptyReadonlyArray<Color>, options?: QuantizeOptions): Quantized => {
    const effective = resolveEffective(color, options?.background);
    const { color: matched, index } = Scale.match(palette, effective, {
        method: '2000',
        ...(options?.background === undefined ? {} : { background: options.background }),
        ...(options?.minContrast === undefined ? {} : { minContrast: options.minContrast, algorithm: 'wcag' as const }),
    });
    return Quantized.make({ depth, color: matched, hex: matched.toHex({ collapse: false }), index });
};

const quantize = (color: Color, depth: DepthValue, options?: QuantizeOptions): Option.Option<Quantized> =>
    Match.value(depth).pipe(
        Match.when('none', () => Option.none<Quantized>()),
        Match.when('truecolor', () => Option.some(quantizeTruecolor(color, options))),
        Match.when('ansi256', () => Option.some(quantizeIndexed(color, 'ansi256', ansi256(CUBE_LEVELS), options))),
        Match.when('ansi16', () => Option.some(quantizeIndexed(color, 'ansi16', ansi16(ANSI_16_RGB), options))),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const TerminalPalette = {
    Depth,
    Quantized,
    quantize,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TerminalPalette };
