import { Color } from '@rasm/color/color';
import { Array, Function, Match, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Depth = 'none' | 'ansi16' | 'ansi256' | 'truecolor';

interface QuantizeOptions {
    readonly background?: Color | undefined;
    readonly minContrast?: number | undefined;
}

interface TerminalPalette {
    readonly Depth: Depth;
    readonly QuantizeOptions: QuantizeOptions;
}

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

const Depth = Schema.Literals<readonly Depth[]>(['none', 'ansi16', 'ansi256', 'truecolor']);
const PaletteIndex = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 255 }));

class Quantized extends Schema.Opaque<Quantized>()(Schema.Struct({ depth: Depth, color: Color, hex: Schema.String, index: Schema.optionalKey(PaletteIndex) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rgbColor = (r: number, g: number, b: number): Color => Color.of('srgb', [r / 255, g / 255, b / 255]);
const ansi16 = Function.memoize((rgb: Array.NonEmptyReadonlyArray<readonly [number, number, number]>): Array.NonEmptyReadonlyArray<Color> => Array.map(rgb, ([r, g, b]) => rgbColor(r, g, b)));
const xterm240 = Function.memoize((levels: readonly number[]): Array.NonEmptyReadonlyArray<Color> => [
    ...Array.makeBy(216, (offset) => rgbColor(levels[Math.floor(offset / 36)] ?? 0, levels[Math.floor((offset % 36) / 6)] ?? 0, levels[offset % 6] ?? 0)),
    ...Array.makeBy(24, (step) => rgbColor(8 + step * 10, 8 + step * 10, 8 + step * 10)),
]);

const quantizeTruecolor = (color: Color, options?: QuantizeOptions): Quantized => {
    const mapped = color.compositeOver(options?.background).toGamut({ space: 'srgb', method: 'css' });
    const resolved = options?.background !== undefined && options.minContrast !== undefined ? mapped.withContrast(options.background, { target: options.minContrast, space: 'srgb' }) : mapped;
    return Quantized.make({ depth: 'truecolor', color: resolved, hex: resolved.toHex({ collapse: false }) });
};

const quantizeIndexed = (color: Color, depth: 'ansi16' | 'ansi256', palette: Array.NonEmptyReadonlyArray<Color>, indexOffset: number, options?: QuantizeOptions): Quantized => {
    const { color: matched, index } = Array.headNonEmpty(color.nearest(palette, options));
    return Quantized.make({ depth, color: matched, hex: matched.toHex({ collapse: false }), index: index + indexOffset });
};

const quantize = (color: Color, depth: Depth, options?: QuantizeOptions): Option.Option<Quantized> =>
    Match.value(depth).pipe(
        Match.when('none', () => Option.none<Quantized>()),
        Match.when('truecolor', () => Option.some(quantizeTruecolor(color, options))),
        Match.when('ansi256', () => Option.some(quantizeIndexed(color, 'ansi256', xterm240(CUBE_LEVELS), 16, options))),
        Match.when('ansi16', () => Option.some(quantizeIndexed(color, 'ansi16', ansi16(ANSI_16_RGB), 0, options))),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const TerminalPalette = { Depth, Quantized, quantize } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TerminalPalette };
