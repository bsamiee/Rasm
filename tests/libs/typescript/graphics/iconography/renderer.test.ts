import { assert, describe, it, layer } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { IconographyError } from '@rasm/iconography/errors';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { spaces } from 'colorjs.io/fn';
import { Effect, Layer, Option, Path, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPng = (bytes: Uint8Array) => {
    const decoded = decode(bytes, { checkCrc: true });
    return {
        width: decoded.width,
        height: decoded.height,
        at: (x: number, y: number) => {
            const offset = (y * decoded.width + x) * decoded.channels;
            return [...decoded.data.subarray(offset, offset + decoded.channels)];
        },
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('Theme & Frame', () => {
    it.effect(
        'decodes Color inputs, computes WCAG contrast, and solves viewports around the ink centroid',
        Effect.fnUntraced(function* () {
            const light = yield* Schema.decodeEffect(Theme)({
                color: 'rgba(0, 0, 0, 0.5)',
                parts: { accent: { fill: '#339af0' } },
            });
            yield* Schema.decodeEffect(Theme)({ color: Color.of(spaces.sRGB, [1, 1, 1]) });
            const expectedWcag = (1 + 0.05) / (((0.5 + 0.055) / 1.055) ** 2.4 + 0.05);
            assert.strictEqual(Math.abs(light.color.contrast(Color.of(spaces.sRGB, [1, 1, 1])) - expectedWcag) < 0.02, true);
            const invalid = yield* Effect.exit(Schema.decodeEffect(Theme)({ color: 'not-a-color' }));
            assert.strictEqual(invalid._tag, 'Failure');

            const canvas = { viewBox: Box.make({ x: -10, y: -10, width: 20, height: 20 }), size: { width: 20, height: 20 } };
            const triangle = { bounds: Box.make({ x: 0, y: 0, width: 9 / 2, height: 9 / 2 }), centroid: Point.of(3 / 2, 3 / 2), radius: Math.hypot(3, 3 / 2) };
            const [grid, optical, emptyOptical, tallDown] = yield* Effect.all([
                Frame.viewport(Frame.cases.PixelGrid.make({ width: 48 }), canvas, Effect.succeedNone),
                Frame.viewport(Frame.cases.OpticalPad.make({ width: 32, padding: 1 / 8 }), canvas, Effect.succeedSome(triangle)),
                Frame.viewport(Frame.cases.OpticalPad.make({ width: 32, padding: 1 / 8 }), canvas, Effect.succeedNone),
                Frame.viewport(Frame.cases.PixelGrid.make({ width: 16 }), { viewBox: Box.make({ x: 0, y: 0, width: 24, height: 48 }), size: { width: 24, height: 48 } }, Effect.succeedNone),
            ]);
            const invalidPad = yield* Effect.exit(Schema.decodeEffect(Frame)({ _tag: 'OpticalPad', width: 16, padding: 1 / 2 }));
            assert.deepStrictEqual(grid, { viewBox: Box.make({ x: -12, y: -12, width: 24, height: 24 }), size: { width: 48, height: 48 }, background: Option.none(), placement: Option.some({ scale: 2, origin: Point.of(-12, -12), fit: Frame.Fit.cases.Exact.make({}) }) });
            assert.deepStrictEqual(optical.viewBox, Box.make({ x: -5 / 2, y: -5 / 2, width: 8, height: 8 }));
            assert.deepStrictEqual(emptyOptical.viewBox, Box.make({ x: -40 / 3, y: -40 / 3, width: 80 / 3, height: 80 / 3 }));
            assert.deepStrictEqual(tallDown.size, { width: 8, height: 16 });
            assert.strictEqual(invalidPad._tag, 'Failure');
        }),
    );
});

layer(Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(Path.layer)), Digest.layerWebCrypto), { excludeTestServices: true })('Renderer', (live) => {
    live.effect(
        'measures, rasterizes straight RGBA/ARGB in-process via resvg-napi, scales DPI, and projects preserveAspectRatio',
        Effect.fnUntraced(function* () {
            const [renderer, accented, outline, physical, empty, parMaster] = yield* Effect.all([
                Renderer,
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect width="12" height="24"/><rect class="accent" x="12" width="12" height="24"/></svg>').pipe(Effect.map(Icon.of)),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="6" y="6" width="12" height="12"/></svg>').pipe(Effect.map(Icon.of)),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="10mm" height="10mm" viewBox="0 0 10 10" fill="currentColor"><rect width="10" height="10"/></svg>').pipe(Effect.map(Icon.of)),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"/>').pipe(Effect.map(Icon.of)),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="48" height="24" viewBox="0 0 24 24" preserveAspectRatio="xMinYMin meet" fill="currentColor"><rect x="2" y="2" width="20" height="20"/></svg>').pipe(Effect.map(Icon.of)),
            ]);
            const [emptyBox, outlineBox] = yield* Effect.all([renderer.measure(empty), renderer.measure(outline)]);
            assert.strictEqual(Option.isNone(emptyBox), true);
            assert.deepStrictEqual(Option.getOrUndefined(outlineBox), Box.make({ x: 5, y: 5, width: 14, height: 14 }));

            const [alphaTheme, blackTheme, lightTheme, darkTheme] = yield* Effect.all([
                Schema.decodeEffect(Theme)({ color: Color.of(spaces.sRGB, [0, 0, 0], 0.6), parts: { accent: { fill: '#339af0' } } }),
                Schema.decodeEffect(Theme)({ color: '#000000' }),
                Schema.decodeEffect(Theme)({ color: '#112233' }),
                Schema.decodeEffect(Theme)({ color: '#eef0ff' }),
            ]);
            const accentedPng = readPng(yield* renderer.png(accented, { theme: alphaTheme, frame: Frame.cases.PixelGrid.make({ width: 24 }) }));
            assert.deepStrictEqual(accentedPng.at(18, 12), [0x33, 0x9a, 0xf0, 0xff]);
            const leftPixel = accentedPng.at(4, 12);
            assert.deepStrictEqual(leftPixel.slice(0, 3), [0, 0, 0]);
            assert.strictEqual(Math.abs((leftPixel[3] ?? 0) - 153) <= 1, true);

            const white = Color.of(spaces.sRGB, [1, 1, 1]);
            const transparent = Color.of(spaces.sRGB, [1, 1, 1], 0);
            const padded = readPng(yield* renderer.png(outline, { theme: blackTheme, frame: Frame.cases.OpticalPad.make({ width: 32, padding: 1 / 8, background: white }) }));
            assert.deepStrictEqual([padded.width, padded.height, ...padded.at(0, 0)], [32, 32, 0xff, 0xff, 0xff, 0xff]);

            const [withBg, withZeroBg, emptyPng] = yield* Effect.all([
                renderer.svg(outline, { theme: { light: blackTheme, dark: blackTheme }, frame: Frame.cases.Contain.make({ width: 32, height: 32, background: white }) }),
                renderer.svg(outline, { theme: { light: blackTheme, dark: blackTheme }, frame: Frame.cases.Contain.make({ width: 32, height: 32, background: transparent }) }),
                renderer.png(empty, { frame: Frame.cases.OpticalPad.make({ width: 24, padding: 1 / 12 }) }),
            ]);
            assert.strictEqual(withBg.match(/<rect\b/gu)?.length, 2);
            assert.strictEqual(withZeroBg.match(/<rect\b/gu)?.length, 1);
            assert.deepStrictEqual([readPng(emptyPng).width, readPng(emptyPng).height], [24, 24]);

            const [png96, png300, themed300, badDpi] = yield* Effect.all([renderer.png(physical, { dpi: 96 }), renderer.png(physical, { dpi: 300 }), renderer.png(physical, { theme: lightTheme, dpi: 300 }), Effect.flip(renderer.png(physical, { dpi: 0 }))]);
            assert.isAbove(readPng(png300).width, readPng(png96).width * 2);
            assert.deepStrictEqual([readPng(themed300).width, readPng(themed300).height], [readPng(png300).width, readPng(png300).height]);
            assert.instanceOf(badDpi, IconographyError);
            assert.deepStrictEqual(badDpi.reason, { _tag: 'Attribute', name: 'dpi', value: '0' });

            const [vector, adaptive, rgba, argb] = yield* Effect.all([
                renderer.svg(parMaster, { theme: lightTheme, optimize: true }),
                renderer.svg(parMaster, { theme: { light: lightTheme, dark: darkTheme }, frame: Frame.cases.OpticalPad.make({ width: 32, padding: 1 / 8 }), optimize: true }),
                renderer.pixels(parMaster, { theme: lightTheme, frame: Frame.cases.Contain.make({ width: 8, height: 8 }) }),
                renderer.pixels(parMaster, { theme: lightTheme, frame: Frame.cases.Contain.make({ width: 8, height: 8 }), order: 'argb' }),
            ]);
            assert.strictEqual(vector.includes('<svg') && !vector.includes('<image'), true);
            assert.strictEqual(adaptive.includes('@media (prefers-color-scheme:dark)') && adaptive.includes('viewBox="-1.333 -1.333 26.667 26.667"'), true);
            const inkIdx = (4 * 8 + 2) * 4;
            const emptyIdx = (4 * 8 + 6) * 4;
            assert.deepStrictEqual([...rgba.data.subarray(inkIdx, inkIdx + 4)], [0x11, 0x22, 0x33, 0xff]);
            assert.deepStrictEqual([...argb.data.subarray(inkIdx, inkIdx + 4)], [0xff, 0x11, 0x22, 0x33]);
            assert.deepStrictEqual([...rgba.data.subarray(emptyIdx, emptyIdx + 4)], [0, 0, 0, 0]);
        }),
    );
});
