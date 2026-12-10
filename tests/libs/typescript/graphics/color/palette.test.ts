import { Buffer } from 'node:buffer';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorError } from '@rasm/color/errors';
import { Raster } from '@rasm/color/image/raster';
import { Palette } from '@rasm/color/theme/palette';
import { Scale } from '@rasm/color/theme/scale';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Terminal } from '@rasm/color/theme/terminal';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Formatter, Match, Option, Result, Schema } from 'effect';
import { type AtRule, type Declaration, parse } from 'postcss';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UnitChannel = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const SrgbTriple = Schema.Tuple([UnitChannel, UnitChannel, UnitChannel]);

const PALETTE = Palette.make({
    name: 'Studio — فارسی 🎨',
    groups: [
        Palette.Group.make({
            name: 'Brand — فارسی 🎨',
            swatches: [
                Palette.Swatch.make({ name: 'Primary 红', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.85, 0.25, 0.15]) }, kind: 'global' }),
                Palette.Swatch.make({ name: 'Warm 太陽', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, kind: 'spot' }),
                Palette.Swatch.make({ name: 'Accent HSB', value: { _tag: 'Color', color: Color.of(spaces.HSV, [210, 80, 90]) }, kind: 'process' }),
            ],
        }),
        Palette.Group.make({
            name: 'Print',
            swatches: [Palette.Swatch.make({ name: 'Process Cyan', value: { _tag: 'Cmyk', c: 0.8, m: 0.1, y: 0, k: 0.2 }, kind: 'process' }), Palette.Swatch.make({ name: 'Neutral 50', value: { _tag: 'Gray', gray: 0.5 }, kind: 'process' })],
        }),
    ],
    swatches: [],
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const coord = (color: Color, index: 0 | 1 | 2): number => color.coords[index] ?? Number.NaN;

const expectCmyk = Match.type<typeof Palette.Swatch.fields.value.Type>().pipe(
    Match.tag('Cmyk', ({ c, m, y, k }) => ({ c, m, y, k })),
    Match.orElse((value) => assert.fail(`expected Cmyk swatch, got ${value._tag}`)),
);
const expectColor = Match.type<typeof Palette.Swatch.fields.value.Type>().pipe(
    Match.tag('Color', ({ color }) => color),
    Match.orElse((value) => assert.fail(`expected Color swatch, got ${value._tag}`)),
);
const expectGray = Match.type<typeof Palette.Swatch.fields.value.Type>().pipe(
    Match.tag('Gray', ({ gray }) => gray),
    Match.orElse((value) => assert.fail(`expected Gray swatch, got ${value._tag}`)),
);
const expectIndexed = Match.type<typeof Terminal.Code.Type>().pipe(
    Match.tag('Indexed', ({ index, color }) => ({ index, color })),
    Match.orElse((value) => assert.fail(`expected Indexed terminal code, got ${value._tag}`)),
);

const isAtRuleNamed =
    (name: string, params: string) =>
    (rule: AtRule): boolean =>
        rule.name === name && rule.params === params;

const isDecl =
    (prop: string, value: string) =>
    (decl: Declaration): boolean =>
        decl.prop === prop && decl.value === value;

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/color palettes, scales, schemes, and terminal quantization', () => {
    it.effect(
        'encodes ASE Lab wire lightness and preserves Lab and CMYK swatches',
        Effect.fnUntraced(function* () {
            const aseBytes = yield* Effect.fromResult(PALETTE.toAse());
            const labTagOffset = Buffer.from(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).indexOf('LAB ');
            assert.isAtLeast(labTagOffset, 0, 'ASE LAB tag');
            assert.closeTo(new DataView(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).getFloat32(labTagOffset + 4, false), 0.625, 1e-6, 'ASE wire L in [0, 1]');

            const aseDecoded = yield* Effect.fromResult(Palette.fromAse(aseBytes));
            const brandGroup = yield* Effect.fromOption(Array.get(aseDecoded.groups, 0));
            const printGroup = yield* Effect.fromOption(Array.get(aseDecoded.groups, 1));
            const aseWarm = expectColor((yield* Effect.fromOption(Array.get(brandGroup.swatches, 1))).value);
            assert.strictEqual(aseWarm.space, spaces.Lab);
            Array.zip(aseWarm.coords, [62.5, 34.25, -21.5]).forEach(([got, want], channel) => {
                assert.closeTo(got ?? Number.NaN, want, 1e-4, `ASE Lab[${channel}]`);
            });
            const aseCmyk = expectCmyk((yield* Effect.fromOption(Array.get(printGroup.swatches, 0))).value);
            assert.closeTo(aseCmyk.c, 0.8, 1e-5);
            assert.closeTo(aseCmyk.k, 0.2, 1e-5);
        }),
    );

    it.effect(
        'encodes ACO v1 and v2 swatches with negative Lab b and HSB coordinates',
        Effect.fnUntraced(function* () {
            const acoV2Bytes = yield* Effect.fromResult(PALETTE.toAco(2));
            const acoView = new DataView(acoV2Bytes.buffer, acoV2Bytes.byteOffset, acoV2Bytes.byteLength);
            assert.deepStrictEqual([acoView.getUint16(34, false), acoView.getUint16(36, false)], [2, 13_107]);
            const acoV2 = yield* Effect.fromResult(Palette.fromAco(acoV2Bytes));
            assert.strictEqual(acoV2.swatches.length, 5);
            const acoLab = expectColor((yield* Effect.fromOption(Array.get(acoV2.swatches, 1))).value);
            assert.strictEqual(acoLab.space, spaces.Lab);
            Array.zip(acoLab.coords, [62.5, 34.25, -21.5]).forEach(([got, want], channel) => {
                assert.closeTo(got ?? Number.NaN, want, 0.02, `ACO v2 Lab[${channel}] (negative two's complement b)`);
            });
            const acoHsb = expectColor((yield* Effect.fromOption(Array.get(acoV2.swatches, 2))).value);
            assert.strictEqual(acoHsb.space, spaces.HSV);
            Array.zip(acoHsb.coords, [210, 80, 90]).forEach(([got, want], channel) => {
                assert.closeTo(got ?? Number.NaN, want, 0.05, `ACO v2 HSB[${channel}]`);
            });

            const acoV1 = yield* Effect.fromResult(Palette.fromAco(yield* Effect.fromResult(PALETTE.toAco(1))));
            assert.closeTo(expectGray((yield* Effect.fromOption(Array.get(acoV1.swatches, 4))).value), 0.5, 1e-3);
        }),
    );

    it.effect(
        'round-trips DTCG color tokens and preserves spot metadata only with an extension',
        Effect.fnUntraced(function* () {
            const dtcgStandard = yield* Effect.fromResult(PALETTE.toDtcg());
            assert.notInclude(dtcgStandard, '$extensions');
            const dtcgDecoded = yield* Effect.fromResult(Palette.fromDtcg(dtcgStandard));
            const dtcgWarm = expectColor((yield* Effect.fromOption(Array.get((yield* Effect.fromOption(Array.get(dtcgDecoded.groups, 0))).swatches, 1))).value);
            assert.strictEqual(dtcgWarm.space, spaces.Lab);
            assert.closeTo(coord(dtcgWarm, 2), -21.5, 1e-6);

            const extensionKey = 'com.example.swatch';
            const dtcgExtended = yield* Effect.fromResult(Palette.fromDtcg(yield* Effect.fromResult(PALETTE.toDtcg({ extensionKey })), extensionKey));
            assert.strictEqual((yield* Effect.fromOption(Array.get((yield* Effect.fromOption(Array.get(dtcgExtended.groups, 0))).swatches, 1))).kind, 'spot');
        }),
    );

    it.effect(
        'resolves DTCG aliases and rejects alias cycles',
        Effect.fnUntraced(function* () {
            const aliasedJson = Formatter.formatJson({
                $type: 'color',
                base: { $value: { colorSpace: 'srgb', components: [0.2, 0.4, 0.8] } },
                link: { $value: '{base}' },
            });
            const aliased = yield* Effect.fromResult(Palette.fromDtcg(aliasedJson));
            assert.strictEqual(aliased.swatches.length, 2);
            assert.isTrue(expectColor((yield* Effect.fromOption(Array.get(aliased.swatches, 1))).value).equals(Color.of(spaces.sRGB, [0.2, 0.4, 0.8])));

            const cyclicJson = Formatter.formatJson({ $type: 'color', a: { $value: '{b}' }, b: { $value: '{a}' } });
            assert.strictEqual(Palette.fromDtcg(cyclicJson).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Codec');
        }),
    );

    it.each([
        { format: 'ase', run: () => Palette.fromAse(new Uint8Array(10)) },
        { format: 'aco', run: () => Palette.fromAco(new Uint8Array(6)) },
        { format: 'dtcg', run: () => Palette.fromDtcg('{ not valid json') },
    ] as const)('rejects corrupt $format input with ColorError Codec', ({ format, run }) => {
        const failed = run().pipe(Result.flip, Result.getOrThrow);
        assert.instanceOf(failed, ColorError);
        assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Codec', format]);
    });

    it.prop(
        'round-trips arbitrary sRGB swatches through ASE and ACO v2',
        { rgb: SrgbTriple },
        ({ rgb }) => {
            const palette = Palette.make({ swatches: [Palette.Swatch.make({ name: 'Sample', value: { _tag: 'Color', color: Color.of(spaces.sRGB, rgb) } })] });
            const fromAse = expectColor(Option.getOrThrow(Array.head(Result.getOrThrow(Palette.fromAse(Result.getOrThrow(palette.toAse()))).swatches)).value);
            const fromAco = expectColor(Option.getOrThrow(Array.head(Result.getOrThrow(Palette.fromAco(Result.getOrThrow(palette.toAco(2)))).swatches)).value);
            Array.zip(fromAse.coords, rgb).forEach(([got, want]) => assert.closeTo(got ?? Number.NaN, want, 1e-5));
            Array.zip(fromAco.coords, rgb).forEach(([got, want]) => assert.closeTo(got ?? Number.NaN, want, 1e-4));
        },
        { arbitrary: { seed: 42 } },
    );

    it.each([
        { rule: Palette.Harmony.cases.Complementary.make({}), hues: [30, 210] },
        { rule: Palette.Harmony.cases.Triadic.make({}), hues: [30, 150, 270] },
        { rule: Palette.Harmony.cases.Analogous.make({ angle: 30 }), hues: [0, 30, 60] },
        { rule: Palette.Harmony.cases.SplitComplementary.make({ angle: 30 }), hues: [30, 180, 240] },
    ])('rotates seed hue for $rule._tag harmony', ({ rule, hues }) => {
        const seed = Color.of(spaces.OKLCH, [0.6, 0.05, 30]);
        const { swatches } = Palette.fromHarmony(seed, rule);
        assert.strictEqual(swatches.length, hues.length);
        Array.zip(swatches, hues).forEach(([swatch, hue]) => {
            const color = expectColor(swatch.value);
            assert.closeTo(coord(color, 0), 0.6, 1e-5);
            assert.closeTo(coord(color, 1), 0.05, 1e-5);
            assert.closeTo(((((coord(color, 2) - hue + 180) % 360) + 360) % 360) - 180, 0, 1e-4);
        });
    });

    it.effect(
        'extracts dominant colors from rasters and rejects transparent pixels',
        Effect.fnUntraced(function* () {
            const raster = Raster.make({
                width: 2,
                height: 2,
                space: spaces.sRGB,
                channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
                data: new Uint8Array([220, 20, 20, 220, 20, 20, 220, 20, 20, 20, 40, 220]),
            });
            const extracted = yield* Effect.fromResult(Palette.fromPixels(raster, { count: 2 }));
            assert.strictEqual(extracted.palette.swatches.length, 2);
            assert.isBelow(extracted.dominant.deltaE(Color.of(spaces.sRGB, [220 / 255, 20 / 255, 20 / 255]), 'OK'), 0.02);

            const transparent = Raster.make({
                width: 1,
                height: 1,
                space: spaces.sRGB,
                channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }),
                data: new Uint8Array([100, 100, 100, 0]),
            });
            assert.strictEqual(Palette.fromPixels(transparent, { count: 2 }).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Range');
        }),
    );

    it('solves tonal scale with each contrast target and retains gamut', () => {
        const white = Color.of(spaces.sRGB, [1, 1, 1]);
        const scale = Scale.solve(Color.of(spaces.OKLCH, [0.6, 0.16, 250]), {
            backdrops: [white],
            targets: [{ WCAG21: 3 }, { WCAG21: 4.5 }, { WCAG21: 7 }],
            shift: 10,
        });
        assert.strictEqual(scale.stops.length, 3);
        [3, 4.5, 7].forEach((target) => {
            const stop = Option.getOrThrow(scale.at({ WCAG21: target }));
            assert.isAtLeast(stop.contrast(white), target);
            assert.isTrue(stop.inGamut(spaces.sRGB));
        });
    });

    it('derives accessible light and dark palettes', () => {
        const scheme = ColorScheme.default;
        assert.deepStrictEqual(scheme.verify(), []);
        [scheme.light, scheme.dark].forEach(({ canvas, foreground }) => assert.isAtLeast(foreground.contrast(canvas), 7));
        assert.isAbove(scheme.light.canvas.luminance(), scheme.dark.canvas.luminance());
        assert.strictEqual(ColorScheme.mode(Color.of(spaces.sRGB, [0.95, 0.95, 0.95])), 'light');
        assert.strictEqual(ColorScheme.mode(Color.of(spaces.sRGB, [0.1, 0.1, 0.1])), 'dark');
    });

    it('reports a body contrast failure when foreground equals its canvas', () => {
        const scheme = ColorScheme.default;
        const broken = ColorScheme.make({ ...scheme, light: { ...scheme.light, foreground: scheme.light.canvas } });
        assert.deepInclude(broken.verify(), { _tag: 'Contrast', mode: 'light', role: 'foreground', index: 0, backdrop: ['canvas'], algorithm: 'WCAG21', contrast: 1, minimum: 7 });
    });

    it('derives distinct tonal and monochrome schemes meeting body contrast', () => {
        const scheme = ColorScheme.default;
        const tonal = Result.getOrThrow(ColorScheme.derive({ variant: { _tag: 'Tonal' } }));
        assert.isAtLeast(tonal.light.foreground.contrast(tonal.light.canvas), 7);

        const monochrome = Result.getOrThrow(ColorScheme.solve('light', { variant: { _tag: 'Monochrome' } }));
        assert.deepStrictEqual(monochrome.verify(), []);
        assert.isBelow(coord(monochrome.light.accent.to(spaces.OKLCH), 1), 0.005, 'Monochrome accent stays achromatic');
        assert.isAbove(coord(scheme.light.accent.to(spaces.OKLCH), 1), 0.1, 'default accent is chromatic');
    });

    it('solves a high contrast scheme and adapts the requested seed', () => {
        const highContrast = Result.getOrThrow(ColorScheme.solve('light', { contrast: { _tag: 'High' } }));
        assert.isAbove(highContrast.light.secondary.contrast(highContrast.light.canvas), 4.5);
        assert.isAtLeast(highContrast.light.foreground.contrast(highContrast.light.canvas), 7);

        const solved = Result.getOrThrow(ColorScheme.solve('light', { seeds: { light: Color.of(spaces.sRGB, [0.5, 0.5, 0.5]) } }));
        assert.isAtLeast(solved.light.foreground.contrast(solved.light.canvas), 7);
    });

    it('emits adaptive foreground tokens under the requested CSS layer', () => {
        const scheme = ColorScheme.default;
        const css = Result.getOrThrow(scheme.toCss({ layer: 'tokens' }));
        const ast = parse(css);
        const atRules: readonly AtRule[] = ast.nodes.filter((node): node is AtRule => node.type === 'atrule');
        assert.isTrue(atRules.some(isAtRuleNamed('property', '--color-canvas-light')));
        const layerRule = Option.getOrThrow(Array.findFirst(atRules, isAtRuleNamed('layer', 'tokens')));
        const decls = Option.getOrThrow(Option.fromUndefinedOr(layerRule.nodes))
            .filter((node) => node.type === 'rule')
            .flatMap((node) => node.nodes.filter((child): child is Declaration => child.type === 'decl'));
        assert.isTrue(decls.some(isDecl('color-scheme', 'light dark')));
        assert.isTrue(decls.some(isDecl('--color-foreground', 'light-dark(var(--color-foreground-light), var(--color-foreground-dark))')));
    });

    it('quantizes colors across 4-bit, 8-bit, and 24-bit terminals with reported overrides and contrast constraints', () => {
        const t4 = Terminal.make({ depth: { _tag: 'Indexed', bits: 4 } });
        const t8 = Terminal.make({ depth: { _tag: 'Indexed', bits: 8 } });
        const t24 = Terminal.make({ depth: { _tag: 'Direct', bits: 24 } });

        const red = Color.of(spaces.sRGB, [1, 0, 0]);
        const q4 = expectIndexed(t4.quantize(red));
        const q8 = expectIndexed(t8.quantize(red));
        const q24 = t24.quantize(red);

        assert.strictEqual(q24._tag, 'Direct');
        assert.strictEqual(q24.color.toHex(), '#ff0000');
        assert.strictEqual(q4.index, 9);
        assert.strictEqual(q8.index, 196);
        assert.strictEqual(q8.color.toHex(), '#ff0000');

        const white = Color.of(spaces.sRGB, [1, 1, 1]);
        const contrasted = t8.quantize(Color.of(spaces.sRGB, [0.9, 0.9, 0.9]), { background: white, level: { WCAG21: 4.5 } });
        assert.isAtLeast(contrasted.color.contrast(white), 4.5);

        const customReported = Schema.decodeSync(Terminal)({ depth: 4, reported: ['#112233'] });
        const reported = expectIndexed(customReported.quantize(Color.of(spaces.sRGB, [17 / 255, 34 / 255, 51 / 255])));
        assert.strictEqual(reported.index, 0);
        assert.strictEqual(reported.color.toHex(), '#112233');
    });
});
