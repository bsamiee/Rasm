import { Buffer } from 'node:buffer';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorError } from '@rasm/color/errors';
import { Palette } from '@rasm/color/theme/palette';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Match, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PALETTE = Palette.make({
    name: 'Studio — فارسی 🎨',
    groups: [
        Palette.Group.make({
            name: 'Brand — فارسی 🎨',
            swatches: [Palette.Swatch.make({ name: 'Primary 红', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.85, 0.25, 0.15]) }, kind: 'global' }), Palette.Swatch.make({ name: 'Warm 太陽', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, kind: 'spot' })],
        }),
        Palette.Group.make({
            name: 'Print',
            swatches: [Palette.Swatch.make({ name: 'Process Cyan', value: { _tag: 'Cmyk', c: 0.8, m: 0.1, y: 0, k: 0.2 }, kind: 'process' }), Palette.Swatch.make({ name: 'Neutral 50', value: { _tag: 'Gray', gray: 0.5 }, kind: 'process' })],
        }),
    ],
    swatches: [],
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const expectCmyk = Match.type<typeof Palette.Swatch.fields.value.Type>().pipe(
    Match.tag('Cmyk', ({ c, m, k }) => ({ c, m, k })),
    Match.orElse((value) => assert.fail(`expected Cmyk swatch, got ${value._tag}`)),
);
const expectLabColor = Match.type<typeof Palette.Swatch.fields.value.Type>().pipe(
    Match.tag('Color', ({ color }) => color),
    Match.orElse((value) => assert.fail(`expected Color swatch, got ${value._tag}`)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color palettes and schemes', () => {
    it.effect(
        'round-trips multi-group palettes across ASE, ACO v1/v2, and standard/extended DTCG 2025.10 with exact Lab/CMYK scaling',
        Effect.fnUntraced(function* () {
            const aseBytes = yield* Effect.fromResult(PALETTE.toAse());
            const labTagOffset = Buffer.from(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).indexOf('LAB ');
            assert.isAtLeast(labTagOffset, 0, 'ASE LAB tag');
            assert.closeTo(new DataView(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).getFloat32(labTagOffset + 4, false), 0.625, 1e-6, 'ASE wire L in [0, 1]');

            const aseDecoded = yield* Effect.fromResult(Palette.fromAse(aseBytes));
            const [brandGroup, printGroup] = aseDecoded.groups;
            const primarySwatch = yield* Effect.fromOption(Array.get(brandGroup?.swatches ?? [], 0));
            const warmSwatch = yield* Effect.fromOption(Array.get(brandGroup?.swatches ?? [], 1));
            const cyanSwatch = yield* Effect.fromOption(Array.get(printGroup?.swatches ?? [], 0));
            assert.deepStrictEqual([aseDecoded.groups.length, brandGroup?.name, primarySwatch.name, primarySwatch.kind, warmSwatch.name, warmSwatch.kind], [2, 'Brand — فارسی 🎨', 'Primary 红', 'global', 'Warm 太陽', 'spot']);
            const aseWarm = expectLabColor(warmSwatch.value);
            assert.strictEqual(aseWarm.space, spaces.Lab);
            Array.zip(aseWarm.coords, [62.5, 34.25, -21.5]).forEach(([got, want], channel) => {
                assert.closeTo(got ?? Number.NaN, want, 1e-4, `ASE Lab[${channel}]`);
            });
            const aseCmyk = expectCmyk(cyanSwatch.value);
            assert.closeTo(aseCmyk.c, 0.8, 1e-5);
            assert.closeTo(aseCmyk.k, 0.2, 1e-5);

            const acoV2Bytes = yield* Effect.fromResult(PALETTE.toAco(2));
            const acoView = new DataView(acoV2Bytes.buffer, acoV2Bytes.byteOffset, acoV2Bytes.byteLength);
            assert.deepStrictEqual([acoView.getUint16(24, false), acoView.getUint16(26, false)], [2, Math.round((1 - 0.8) * 65_535)]);
            const acoV2 = yield* Effect.fromResult(Palette.fromAco(acoV2Bytes));
            assert.strictEqual(acoV2.swatches.length, 4);
            assert.strictEqual(acoV2.swatches[1]?.name, 'Warm 太陽');
            const acoCmyk = expectCmyk((yield* Effect.fromOption(Array.get(acoV2.swatches, 2))).value);
            assert.closeTo(acoCmyk.c, 0.8, 1e-4);
            assert.closeTo(acoCmyk.m, 0.1, 1e-4);
            assert.closeTo(acoCmyk.k, 0.2, 1e-4);

            const acoV1 = yield* Effect.fromResult(Palette.fromAco(yield* Effect.fromResult(PALETTE.toAco(1))));
            const acoV1Gray = Match.value((yield* Effect.fromOption(Array.get(acoV1.swatches, 3))).value).pipe(
                Match.tag('Gray', ({ gray }) => gray),
                Match.orElse((value) => assert.fail(`expected Gray swatch, got ${value._tag}`)),
            );
            assert.closeTo(acoV1Gray, 0.5, 1e-3);

            const dtcgStandard = yield* Effect.fromResult(PALETTE.toDtcg());
            assert.notInclude(dtcgStandard, '$extensions');
            const dtcgStandardDecoded = yield* Effect.fromResult(Palette.fromDtcg(dtcgStandard));
            assert.strictEqual(dtcgStandardDecoded.groups.length, 2);
            const dtcgStandardWarm = yield* Effect.fromOption(Array.get(dtcgStandardDecoded.groups[0]?.swatches ?? [], 1));
            assert.strictEqual(dtcgStandardWarm.name, 'Warm 太陽');
            const dtcgWarm = expectLabColor(dtcgStandardWarm.value);
            assert.strictEqual(dtcgWarm.space, spaces.Lab);
            assert.closeTo(dtcgWarm.coords[0] ?? Number.NaN, 62.5, 1e-6);

            const extensionKey = 'com.example.swatch';
            const dtcgExtended = yield* Effect.fromResult(Palette.fromDtcg(yield* Effect.fromResult(PALETTE.toDtcg({ extensionKey })), extensionKey));
            assert.strictEqual(dtcgExtended.groups[0]?.swatches[1]?.kind, 'spot');
            assert.closeTo(expectCmyk((yield* Effect.fromOption(Array.get(dtcgExtended.groups[1]?.swatches ?? [], 0))).value).c, 0.8, 1e-6);
        }),
    );

    it.each([
        { format: 'ase', run: () => Palette.fromAse(new Uint8Array(10)) },
        { format: 'aco', run: () => Palette.fromAco(new Uint8Array(6)) },
        { format: 'dtcg', run: () => Palette.fromDtcg('{ not valid json') },
    ] as const)('rejects corrupt $format input with ColorError Codec', ({ format, run }) => {
        const failed = Result.flip(run()).pipe(Result.getOrThrow);
        assert.instanceOf(failed, ColorError);
        assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Codec', format]);
    });

    it.effect(
        'derives contrast-verified ColorScheme CSS/palettes/tokens and supports contrast-constrained palette matching',
        Effect.fnUntraced(function* () {
            const scheme = ColorScheme.default;
            assert.deepStrictEqual(scheme.verify(), []);
            assert.deepStrictEqual([scheme.token('canvas').role, scheme.token('canvas').adaptive], ['canvas', true]);
            assert.strictEqual(scheme.toPalette('Default').groups.length, 2);

            const layered = yield* Effect.fromResult(scheme.toCss({ layer: 'tokens' }));
            ['@property --color-canvas-light {', '@layer tokens {', '--color-foreground: light-dark(var(--color-foreground-light), var(--color-foreground-dark));', '@media (color-gamut: p3) {', 'color-scheme: light dark;'].forEach((snippet) => assert.include(layered, snippet));

            const ensuredFg = scheme.light.foreground.withContrast([scheme.light.panel], { level: { WCAG21: 4.5 } });
            assert.isAtLeast(ensuredFg.contrast(scheme.light.panel), 4.5);

            const samplePalette = [Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [0.5, 0.5, 0.5]), Color.of(spaces.sRGB, [0.85, 0.25, 0.15]), Color.of(spaces.sRGB, [0.15, 0.65, 0.9]), Color.of(spaces.sRGB, [1, 1, 1])] as const;
            const darkPanel = Array.headNonEmpty(scheme.dark.panel.nearest(samplePalette));
            const darkFg = Array.headNonEmpty(scheme.dark.foreground.nearest(samplePalette, { background: darkPanel.color, level: { WCAG21: 4.5 } }));
            assert.isAtLeast(darkFg.color.contrast(darkPanel.color), 4.5);

            const midGray = Color.of(spaces.sRGB, [0.5, 0.5, 0.5]);
            assert.isAbove(Array.headNonEmpty(midGray.nearest(samplePalette, { background: midGray, level: { WCAG21: 10 } })).color.contrast(midGray), 3.5);
        }),
    );
});
