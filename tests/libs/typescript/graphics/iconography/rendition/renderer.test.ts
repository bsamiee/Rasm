import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { IconographyError } from '@rasm/iconography/errors';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Effect, Layer, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';
import { parse } from 'postcss';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RENDERER_LAYER = Layer.mergeAll(layer, Digest.layerWebCrypto, ResvgRenderer.layer.pipe(Layer.provide(layer)));
const WHITE = Color.of(Color.gamuts.sRGB.space, [1, 1, 1]);
const BLACK = Color.of(Color.gamuts.sRGB.space, [0, 0, 0]);
const TRANSPARENT = Color.of(Color.gamuts.sRGB.space, [1, 1, 1], 0);
const LIGHT_THEME = Theme.make({ color: Color.of(Color.gamuts.sRGB.space, [0x11 / 255, 0x22 / 255, 0x33 / 255]) });
const DARK_THEME = Theme.make({ color: WHITE });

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

it.layer(RENDERER_LAYER)('ResvgRenderer', (suite) => {
    suite.effect('measures painted ink bounds and returns none on empty icons', () =>
        Effect.gen(function* () {
            const renderer = yield* Renderer;
            const [solid, empty] = yield* Effect.all([
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="6" width="10" height="8"/></svg>').pipe(Effect.map((m) => Icon.of(m))),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"></svg>').pipe(Effect.map((m) => Icon.of(m))),
            ]);
            const measured = Option.getOrThrow(yield* renderer.measure(solid, { theme: Theme.make({ color: BLACK }) }));
            assert.closeTo(measured.x, 4, 1e-3);
            assert.closeTo(measured.y, 6, 1e-3);
            assert.closeTo(measured.width, 10, 1e-3);
            assert.closeTo(measured.height, 8, 1e-3);
            assert.isTrue(Option.isNone(yield* renderer.measure(empty)));
        }),
    );

    suite.effect('renders SVG with opaque vs transparent background rects, baked themes, and adaptive CSS parsed via PostCSS', () =>
        Effect.gen(function* () {
            const renderer = yield* Renderer;
            const icon = Icon.of(yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16"/></svg>'));

            const [withBg, withZeroBg, baked, adaptive] = yield* Effect.all([
                renderer.svg(icon, { theme: { light: LIGHT_THEME, dark: DARK_THEME }, frame: Frame.cases.Contain.make({ width: 32, height: 32, background: WHITE }) }),
                renderer.svg(icon, { theme: { light: LIGHT_THEME, dark: DARK_THEME }, frame: Frame.cases.Contain.make({ width: 32, height: 32, background: TRANSPARENT }) }),
                renderer.svg(icon, { theme: LIGHT_THEME, optimize: true }),
                renderer.svg(icon, { theme: { light: LIGHT_THEME, dark: DARK_THEME }, frame: Frame.cases.OpticalPad.make({ width: 32, padding: 1 / 8 }), optimize: true }),
            ]);

            const [bgRoot, zeroBgRoot, adaptiveRoot] = yield* Effect.all([Master.parseSvgRoot(withBg, 'bg'), Master.parseSvgRoot(withZeroBg, 'zero-bg'), Master.parseSvgRoot(adaptive, 'adaptive')]);
            assert.strictEqual(Master.descendants(bgRoot).filter(({ localName }) => localName === 'rect').length, 2);
            assert.strictEqual(Master.descendants(zeroBgRoot).filter(({ localName }) => localName === 'rect').length, 1);
            const bakedPixels = readPng(yield* renderer.png(Icon.of(yield* Master.parse(baked))));
            assert.deepStrictEqual(bakedPixels.at(12, 12), [0x11, 0x22, 0x33, 0xff]);
            assert.deepStrictEqual(bakedPixels.at(0, 0), [0, 0, 0, 0]);

            const styleText = Master.descendants(adaptiveRoot)
                .filter(({ localName }) => localName === 'style')
                .flatMap(({ children }) => children)
                .filter((child) => typeof child === 'string')
                .join('');
            const cssAst = parse(styleText);
            const declarations = cssAst.nodes.flatMap((node) => (node.type === 'rule' ? node.nodes.flatMap((child) => (child.type === 'decl' ? [`${child.prop}: ${child.value}`] : [])) : []));
            assert.include(declarations, 'color-scheme: light dark');
            assert.isTrue(declarations.some((declaration) => declaration.startsWith('color: light-dark(')));
        }),
    );

    suite.effect('renders PNG with exact DPI scaling ratio and rejects non-positive DPI', () =>
        Effect.gen(function* () {
            const renderer = yield* Renderer;
            const physical = Icon.of(yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="1in" viewBox="0 0 24 24" fill="currentColor"><rect x="2" y="2" width="20" height="20"/></svg>'));
            const [png96, png300, themed300, badDpi] = yield* Effect.all([renderer.png(physical, { dpi: 96 }), renderer.png(physical, { dpi: 300 }), renderer.png(physical, { theme: LIGHT_THEME, dpi: 300 }), Effect.flip(renderer.png(physical, { dpi: 0 }))]);
            const img96 = readPng(png96);
            const img300 = readPng(png300);
            const imgThemed = readPng(themed300);
            assert.strictEqual(img96.width, 96);
            assert.strictEqual(img300.width, 300);
            assert.strictEqual(img300.height, 300);
            assert.deepStrictEqual([imgThemed.width, imgThemed.height], [300, 300]);
            assert.deepStrictEqual(imgThemed.at(150, 150), [0x11, 0x22, 0x33, 0xff]);
            assert.instanceOf(badDpi, IconographyError);
            assert.deepStrictEqual(badDpi.reason, { _tag: 'Attribute', name: 'dpi', value: '0' });
        }),
    );

    suite.effect('renders semantically identical RGBA and ARGB Raster pixels in their respective byte orders', () =>
        Effect.gen(function* () {
            const renderer = yield* Renderer;
            const half = Icon.of(yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="0" y="0" width="12" height="24"/></svg>'));
            const [rgba, argb] = yield* Effect.all([renderer.pixels(half, { theme: LIGHT_THEME, frame: Frame.cases.Contain.make({ width: 8, height: 8 }) }), renderer.pixels(half, { theme: LIGHT_THEME, frame: Frame.cases.Contain.make({ width: 8, height: 8 }), order: 'argb' })]);
            const inkOffset = (4 * 8 + 2) * 4;
            const emptyOffset = (4 * 8 + 6) * 4;
            assert.deepStrictEqual([...rgba.data.subarray(inkOffset, inkOffset + 4)], [0x11, 0x22, 0x33, 0xff]);
            assert.deepStrictEqual([...argb.data.subarray(inkOffset, inkOffset + 4)], [0xff, 0x11, 0x22, 0x33]);
            assert.deepStrictEqual([...rgba.data.subarray(emptyOffset, emptyOffset + 4)], [0, 0, 0, 0]);

            assert.deepStrictEqual([...argb.data.subarray(emptyOffset, emptyOffset + 4)], [0, 0, 0, 0]);
        }),
    );

    suite.effect('refuses a Sources font configuration that has no inputs', () =>
        Effect.gen(function* () {
            const emptySources = yield* Effect.flip(Schema.decodeEffect(ResvgRenderer.Fonts)({ _tag: 'Sources' }));
            assert.instanceOf(emptySources, Schema.SchemaError);
        }),
    );
});
