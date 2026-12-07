import { Array as EffectArray, Match, Number as EffectNumber, Option, Order, Schema } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Scale } from '#/scale';

// --- [TYPES] ---------------------------------------------------------------------------

interface QuantizeOptions {
    readonly background?: Color | undefined;
    readonly minContrast?: number | undefined;
}

interface PaletteEntry {
    readonly index: number;
    readonly color: Color;
    readonly hex: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ANSI_16_RGB: EffectArray.NonEmptyReadonlyArray<readonly [number, number, number]> = [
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

let cachedAnsi16: Option.Option<EffectArray.NonEmptyReadonlyArray<PaletteEntry>> = Option.none();
let cachedAnsi256: Option.Option<EffectArray.NonEmptyReadonlyArray<PaletteEntry>> = Option.none();

const makeEntry = (index: number, r: number, g: number, b: number): PaletteEntry => {
    const color = Color.of('srgb', [r / 255, g / 255, b / 255]);
    return { index, color, hex: color.toHex({ collapse: false }) };
};

const getAnsi16 = (): EffectArray.NonEmptyReadonlyArray<PaletteEntry> => {
    if (Option.isSome(cachedAnsi16)) {
        return cachedAnsi16.value;
    }
    const created = EffectArray.map(ANSI_16_RGB, ([r, g, b], index) => makeEntry(index, r, g, b));
    cachedAnsi16 = Option.some(created);
    return created;
};

const getAnsi256 = (): EffectArray.NonEmptyReadonlyArray<PaletteEntry> => {
    if (Option.isSome(cachedAnsi256)) {
        return cachedAnsi256.value;
    }
    const created: EffectArray.NonEmptyReadonlyArray<PaletteEntry> = [
        ...getAnsi16(),
        ...EffectArray.makeBy(216, (offset) => makeEntry(16 + offset, CUBE_LEVELS[Math.floor(offset / 36)] ?? 0, CUBE_LEVELS[Math.floor((offset % 36) / 6)] ?? 0, CUBE_LEVELS[offset % 6] ?? 0)),
        ...EffectArray.makeBy(24, (step) => {
            const level = 8 + step * 10;
            return makeEntry(232 + step, level, level, level);
        }),
    ];
    cachedAnsi256 = Option.some(created);
    return created;
};

const resolveEffective = (color: Color, background?: Color): Color => ((color.alpha ?? 1) < 1 && background !== undefined ? Mix.blend(background, color).withAlpha(1) : color.withAlpha(1));

const quantizeTruecolor = (color: Color, options?: QuantizeOptions): Quantized => {
    const background = options?.background;
    const minContrast = options?.minContrast;
    const mapped = Gamut.map(resolveEffective(color, background), { space: 'srgb', method: 'css' });
    const resolved = background !== undefined && minContrast !== undefined && Contrast.measure(mapped, background, 'wcag') < minContrast ? Option.getOrElse(Contrast.solve(mapped, background, { target: minContrast, algorithm: 'wcag', space: 'srgb' }), () => mapped) : mapped;
    return Quantized.make({ depth: 'truecolor', color: resolved, hex: resolved.toHex({ collapse: false }) });
};

const quantizeIndexed = (color: Color, depth: 'ansi16' | 'ansi256', entries: EffectArray.NonEmptyReadonlyArray<PaletteEntry>, options?: QuantizeOptions): Quantized => {
    const background = options?.background;
    const minContrast = options?.minContrast;
    const effective = resolveEffective(color, background);
    if (background !== undefined && minContrast !== undefined) {
        const passing = entries.filter((entry) => Contrast.measure(entry.color, background, 'wcag') >= minContrast);
        if (!EffectArray.isReadonlyArrayNonEmpty(passing)) {
            const bestContrast = EffectArray.max(
                entries,
                Order.mapInput(EffectNumber.Order, (entry) => Contrast.measure(entry.color, background, 'wcag')),
            );
            return Quantized.make({ depth, color: bestContrast.color, hex: bestContrast.hex, index: bestContrast.index });
        }
        return nearestEntry(effective, depth, passing);
    }
    return nearestEntry(effective, depth, entries);
};

const nearestEntry = (target: Color, depth: 'ansi16' | 'ansi256', pool: EffectArray.NonEmptyReadonlyArray<PaletteEntry>): Quantized => {
    const [best] = Scale.nearest(
        EffectArray.map(pool, ({ color }) => color),
        target,
        { count: 1, method: '2000' },
    );
    const matched = (best === undefined ? undefined : pool.find((entry) => entry.color === best)) ?? EffectArray.headNonEmpty(pool);
    return Quantized.make({ depth, color: matched.color, hex: matched.hex, index: matched.index });
};

const quantize = (color: Color, depth: (typeof Depth)['Type'], options?: QuantizeOptions): Option.Option<Quantized> =>
    Match.value(depth).pipe(
        Match.when('none', () => Option.none<Quantized>()),
        Match.when('truecolor', () => Option.some(quantizeTruecolor(color, options))),
        Match.when('ansi256', () => Option.some(quantizeIndexed(color, 'ansi256', getAnsi256(), options))),
        Match.when('ansi16', () => Option.some(quantizeIndexed(color, 'ansi16', getAnsi16(), options))),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const TerminalColor = {
    Depth,
    Quantized,
    quantize,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TerminalColor };
