import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Color } from '@rasm/color/color';
import { Ico } from '@rasm/iconography/containers/ico';
import { Icon } from '@rasm/iconography/icon';
import { WebIcons } from '@rasm/iconography/platforms/web';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Effect, Layer, Option, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEMES = { light: Schema.decodeSync(Theme)({ color: '#000000' }), dark: Schema.decodeSync(Theme)({ color: '#ffffff' }) };
const REQUEST = { theme: SCHEMES, background: Color.of(Color.gamuts.sRGB.space, [1, 1, 1]), base: '/static/', sizes: { favicon: [16, 32], touch: 180, any: [192], maskable: [64], monochrome: [192] } } as const;
const MARK = Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="2" y="2" width="20" height="20"/></svg>').pipe(Effect.map((master) => Icon.of(master)));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layerPosix)), Digest.layerWebCrypto), { excludeTestServices: true })('WebIcons', (it) => {
    it.effect(
        'links each file from its base, and lists one image for the purposes that share it',
        Effect.fnUntraced(function* () {
            const { files, links, manifest } = yield* WebIcons.build(yield* MARK, REQUEST);
            assert.deepStrictEqual(
                Record.map(files, ({ type }) => type),
                { 'favicon.ico': 'image/x-icon', 'icon.svg': 'image/svg+xml', 'apple-touch-icon.png': 'image/png', 'icon-192.png': 'image/png', 'icon-maskable-64.png': 'image/png' },
            );
            assert.deepStrictEqual(links, [
                { rel: 'icon', href: '/static/favicon.ico', type: Option.none(), sizes: Option.some('16x16 32x32') },
                { rel: 'icon', href: '/static/icon.svg', type: Option.some('image/svg+xml'), sizes: Option.some('any') },
                { rel: 'apple-touch-icon', href: '/static/apple-touch-icon.png', type: Option.none(), sizes: Option.none() },
            ]);
            assert.sameDeepMembers(
                [...manifest],
                [
                    { src: '/static/icon-192.png', sizes: '192x192', type: 'image/png', purpose: 'any' },
                    { src: '/static/icon-192.png', sizes: '192x192', type: 'image/png', purpose: 'monochrome' },
                    { src: '/static/icon-maskable-64.png', sizes: '64x64', type: 'image/png', purpose: 'maskable' },
                ],
            );
        }),
    );

    it.effect(
        'paints raster files in the light scheme and the SVG in both',
        Effect.fnUntraced(function* () {
            const icon = yield* MARK;
            const { files } = yield* WebIcons.build(icon, REQUEST);
            const { width, height, channels, data } = decode(Option.getOrThrow(Record.get(files, 'apple-touch-icon.png')).bytes, { checkCrc: true });
            assert.deepStrictEqual([width, height, ...data.subarray(0, 3)], [180, 180, 255, 255, 255]);
            assert.deepStrictEqual([...data.subarray((90 * width + 90) * channels).subarray(0, 3)], [0, 0, 0]);
            assert.strictEqual(new TextDecoder().decode(Option.getOrThrow(Record.get(files, 'icon.svg')).bytes), yield* (yield* Renderer).svg(icon, { theme: SCHEMES, optimize: true }));
            assert.deepStrictEqual(
                (yield* Ico.decode(Option.getOrThrow(Record.get(files, 'favicon.ico')).bytes)).map((image) => [image.width, image.height]),
                [
                    [16, 16],
                    [32, 32],
                ],
            );
        }),
    );

    it.effect(
        'keeps maskable ink in the safe zone of the manifest specification, a circle of 2/5 the width',
        Effect.fnUntraced(function* () {
            const { files } = yield* WebIcons.build(yield* MARK, REQUEST);
            const { width, channels, data } = decode(Option.getOrThrow(Record.get(files, 'icon-maskable-64.png')).bytes, { checkCrc: true });
            const reaches = [...data].flatMap((value, index) => (index % channels === 0 && value < 0x80 ? [Math.hypot((Math.floor(index / channels) % width) + 0.5 - width / 2, Math.floor(index / channels / width) + 0.5 - width / 2)] : []));
            assert.isAbove(reaches.length, 0);
            assert.deepStrictEqual(
                reaches.filter((reach) => reach > (width * 2) / 5),
                [],
            );
        }),
    );

    it.effect.each([
        { size: 'favicon', sizes: { ...REQUEST.sizes, favicon: [0] } },
        { size: 'touch icon', sizes: { ...REQUEST.sizes, touch: 0 } },
    ] as const)(
        'refuses a $size of no pixels',
        Effect.fnUntraced(function* ({ sizes }) {
            assertInstanceOf(yield* Effect.flip(WebIcons.build(yield* MARK, { ...REQUEST, sizes })), Schema.SchemaError);
        }),
    );
});
