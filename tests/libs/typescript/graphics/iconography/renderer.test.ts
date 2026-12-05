import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer as withLayer } from '@effect/vitest';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Palette } from '@rasm/iconography/rendering/palette';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Master } from '@rasm/iconography/source/master';
import { Cause, Effect, Layer, Option, Schema } from 'effect';
import sharp from 'sharp';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIVE_RENDERER = Layer.provideMerge(Renderer.layer, layer);
const ACCENTED_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect width="12" height="24"/><rect class="accent" x="12" width="12" height="24"/></svg>';
const OUTLINE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="6" y="6" width="12" height="12"/></svg>';
const PHYSICAL_SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="10mm" height="10mm" viewBox="0 0 10 10" fill="currentColor"><rect width="10" height="10"/></svg>';
const EMPTY_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"/>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePng = (bytes: Uint8Array) =>
    Effect.tryPromise({
        try: () => sharp(bytes).toColorspace('srgb').ensureAlpha().raw().toBuffer({ resolveWithObject: true }),
        catch: (cause) => new Cause.UnknownError(cause, 'sharp decode'),
    }).pipe(
        Effect.map(({ data, info: { width, height } }) => ({
            width,
            height,
            at: (x: number, y: number) => [...data.subarray((y * width + x) * 4, (y * width + x) * 4 + 4)],
        })),
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe(Palette, () => {
    it.effect(
        'decodes CSS and culori colors, generates CSS, and computes alpha-composited WCAG contrast',
        Effect.fnUntraced(function* () {
            const light = yield* Schema.decodeEffect(Palette)({
                color: 'rgba(0, 0, 0, 0.5)',
                parts: { accent: { fill: '#339af0' } },
            });
            const dark = yield* Schema.decodeEffect(Palette)({ color: { mode: 'rgb', r: 1, g: 1, b: 1, alpha: 1 } });
            assert.strictEqual(dark.color.alpha, undefined);
            assert.strictEqual(light.toCss(), 'svg { color: rgba(0, 0, 0, 0.5) }\n.accent { fill: rgb(51, 154, 240) }');
            assert.strictEqual(Palette.adaptiveCss({ light, dark }).includes('@media (prefers-color-scheme: dark)'), true);
            const white = { mode: 'rgb' as const, r: 1, g: 1, b: 1 };
            assert.strictEqual(light.contrast(white) > 3.9 && light.contrast(white) < 4.1, true);
            assert.strictEqual(light.meetsNonTextContrast(white, 3), true);
            const invalid = yield* Effect.exit(Schema.decodeEffect(Palette)({ color: 'not-a-color' }));
            assert.strictEqual(invalid._tag, 'Failure');
        }),
    );
});

describe(Frame, () => {
    it.effect(
        'solves viewports across Intrinsic, PixelGrid, OpticalPad, and Contain including non-zero viewBox origins',
        Effect.fnUntraced(function* () {
            const nonZeroCanvas = { x: -10, y: -10, width: 20, height: 20 };
            const grid = Frame.viewport(Frame.cases.PixelGrid.make({ width: 48 }), nonZeroCanvas);
            const optical = Frame.viewport(Frame.cases.OpticalPad.make({ width: 32, padding: 4 }), nonZeroCanvas, { x: -5, y: 0, width: 10, height: 0 });
            const tallDown = Frame.viewport(Frame.cases.PixelGrid.make({ width: 16 }), { width: 24, height: 48 });
            const invalidPad = yield* Effect.exit(Schema.decodeEffect(Frame)({ _tag: 'OpticalPad', width: 16, padding: 8 }));
            assert.deepStrictEqual(
                {
                    grid,
                    optical,
                    tallDownSize: tallDown.size,
                    invalidFailed: invalidPad._tag === 'Failure',
                },
                {
                    grid: { viewBox: { x: -12, y: -12, width: 24, height: 24 }, size: { width: 48, height: 48 }, background: Option.none() },
                    optical: { viewBox: { x: -20 / 3, y: -20 / 3, width: 40 / 3, height: 40 / 3 }, size: { width: 32, height: 32 }, background: Option.none() },
                    tallDownSize: { width: 8, height: 16 },
                    invalidFailed: true,
                },
            );
        }),
    );
});

withLayer(LIVE_RENDERER, { excludeTestServices: true })('Renderer', (live) => {
    live.effect(
        'isolates currentColor alpha from named part fills without dimming .accent pixels',
        Effect.fnUntraced(function* () {
            const [renderer, master, palette] = yield* Effect.all([
                Renderer,
                Master.parse(ACCENTED_SVG),
                Schema.decodeEffect(Palette)({
                    color: { mode: 'rgb', r: 0, g: 0, b: 0, alpha: 0.6 },
                    parts: { accent: { fill: '#339af0' } },
                }),
            ]);
            const png = yield* renderer.png(master, { palette, frame: Frame.cases.PixelGrid.make({ width: 24 }) });
            const image = yield* decodePng(png);
            const left = image.at(4, 12);
            const right = image.at(18, 12);
            assert.deepStrictEqual(right, [0x33, 0x9a, 0xf0, 0xff]);
            assert.strictEqual(left[0], 0);
            assert.strictEqual(left[1], 0);
            assert.strictEqual(left[2], 0);
            assert.strictEqual(Math.abs((left[3] ?? 0) - 153) <= 1, true);
        }),
    );

    live.effect(
        'centers OpticalPad ink, supports empty SVGs, isolates background rect from outline stroke, and omits alpha=0 backgrounds',
        Effect.fnUntraced(function* () {
            const [renderer, outline, empty, white, transparent] = yield* Effect.all([Renderer, Master.parse(OUTLINE_SVG), Master.parse(EMPTY_SVG), Schema.decodeEffect(Palette.Color)('#ffffff'), Schema.decodeEffect(Palette.Color)('rgba(255, 255, 255, 0)')]);
            const palette = yield* Schema.decodeEffect(Palette)({ color: '#000000' });
            const padded = yield* renderer.png(outline, { palette, frame: Frame.cases.OpticalPad.make({ width: 32, padding: 4, background: white }) });
            const image = yield* decodePng(padded);
            assert.deepStrictEqual([image.width, image.height], [32, 32]);
            assert.deepStrictEqual(image.at(0, 0), [0xff, 0xff, 0xff, 0xff]);
            const adaptiveWithBg = yield* renderer.adaptiveSvg(outline, { light: palette, dark: palette }, { frame: Frame.cases.Contain.make({ width: 32, height: 32, background: white }) });
            const adaptiveWithZeroBg = yield* renderer.adaptiveSvg(outline, { light: palette, dark: palette }, { frame: Frame.cases.Contain.make({ width: 32, height: 32, background: transparent }) });
            assert.strictEqual(adaptiveWithBg.includes('stroke:none'), true);
            assert.strictEqual(adaptiveWithZeroBg.includes('stroke:none'), false);
            assert.strictEqual(adaptiveWithBg.match(/<rect\b/gu)?.length, 2);
            assert.strictEqual(adaptiveWithZeroBg.match(/<rect\b/gu)?.length, 1);
            const emptyBbox = yield* renderer.measure(empty);
            assert.deepStrictEqual(emptyBbox, { x: 0, y: 0, width: 0, height: 0 });
            const emptyPng = yield* renderer.png(empty, { frame: Frame.cases.OpticalPad.make({ width: 24, padding: 2 }) });
            const emptyImg = yield* decodePng(emptyPng);
            assert.deepStrictEqual([emptyImg.width, emptyImg.height], [24, 24]);
        }),
    );

    live.effect(
        'applies dpi consistently for unthemed and themed physical-unit SVGs and rejects non-integer dpi',
        Effect.fnUntraced(function* () {
            const [renderer, physical, palette] = yield* Effect.all([Renderer, Master.parse(PHYSICAL_SVG), Schema.decodeEffect(Palette)({ color: '#112233' })]);
            const [unthemed96, unthemed300, themed300] = yield* Effect.all([renderer.png(physical, { dpi: 96 }), renderer.png(physical, { dpi: 300 }), renderer.png(physical, { palette, dpi: 300 })]);
            const [img96, img300, imgThemed300] = yield* Effect.all([decodePng(unthemed96), decodePng(unthemed300), decodePng(themed300)]);
            assert.strictEqual(img300.width > img96.width * 2, true);
            assert.deepStrictEqual([imgThemed300.width, imgThemed300.height], [img300.width, img300.height]);
            const badDpi = yield* Effect.flip(renderer.png(physical, { dpi: 96.5 }));
            assert.strictEqual(badDpi.reason._tag, 'Unsupported');
        }),
    );

    live.effect(
        'renders pure vector svg, adaptiveSvg with preserveAspectRatio projection, and RGBA/ARGB pixel buffers',
        Effect.fnUntraced(function* () {
            const [renderer, parMaster, light, dark] = yield* Effect.all([
                Renderer,
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="48" height="24" viewBox="0 0 24 24" preserveAspectRatio="xMinYMin meet" fill="currentColor"><rect x="2" y="2" width="20" height="20"/></svg>'),
                Schema.decodeEffect(Palette)({ color: '#112233' }),
                Schema.decodeEffect(Palette)({ color: '#eef0ff' }),
            ]);
            const vector = yield* renderer.svg(parMaster, { palette: light, optimize: true });
            assert.strictEqual(vector.includes('<image'), false);
            assert.strictEqual(vector.includes('<svg'), true);
            const adaptive = yield* renderer.adaptiveSvg(parMaster, { light, dark }, { frame: Frame.cases.OpticalPad.make({ width: 32, padding: 4 }), optimize: true });
            assert.strictEqual(adaptive.includes('@media (prefers-color-scheme: dark)'), true);
            assert.strictEqual(adaptive.includes('preserveAspectRatio'), false);
            const [rgba, argb] = yield* Effect.all([renderer.pixels(parMaster, { palette: light, frame: Frame.cases.Contain.make({ width: 8, height: 8 }) }), renderer.pixels(parMaster, { palette: light, frame: Frame.cases.Contain.make({ width: 8, height: 8 }), channels: 'argb' })]);
            assert.deepStrictEqual([rgba.width, rgba.height, rgba.channels], [8, 8, 'rgba']);
            assert.deepStrictEqual([argb.width, argb.height, argb.channels], [8, 8, 'argb']);
            const idx = (4 * 8 + 4) * 4;
            assert.deepStrictEqual([argb.data[idx], argb.data[idx + 1], argb.data[idx + 2], argb.data[idx + 3]], [rgba.data[idx + 3], rgba.data[idx], rgba.data[idx + 1], rgba.data[idx + 2]]);
        }),
    );
});
