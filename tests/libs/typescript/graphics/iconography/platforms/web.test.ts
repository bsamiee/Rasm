import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, layer } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { IconFamily } from '@rasm/iconography/family';
import { Ico } from '@rasm/iconography/formats/ico';
import { webIcons } from '@rasm/iconography/platforms/web';
import { Resvg } from '@rasm/iconography/rendering/resvg.node';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Array, Effect, Layer, Option, Record, Result } from 'effect';
import { decode } from 'fast-png';

// --- [FIXTURES] ------------------------------------------------------------------------

const REQUEST = { theme: IconTheme.of(AdaptiveColor.of(Color.black, Color.white)), background: Color.white, base: '/static/', sizes: { favicon: [16, 32], touch: 180, any: [192], maskable: [64], monochrome: [192] } } as const;
const MARK = Effect.fromResult(IconFamily.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="2" y="2" width="20" height="20"/></svg>'));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provide(Resvg.layer(), layerPosix), { excludeTestServices: true })('webIcons', (it) => {
    it.effect(
        'links each file from its base, and lists one image for the purposes that share it',
        Effect.fnUntraced(function* () {
            const { files, links, manifestIcons } = yield* webIcons(yield* MARK, REQUEST);
            assert.deepStrictEqual(
                Record.map(files, ({ type }) => type),
                { 'favicon.ico': 'image/x-icon', 'icon.svg': 'image/svg+xml', 'apple-touch-icon.png': 'image/png', 'icon-192.png': 'image/png', 'icon-maskable-64.png': 'image/png' },
            );
            assert.deepStrictEqual(links, [
                { rel: 'icon', href: '/static/favicon.ico', sizes: '16x16 32x32' },
                { rel: 'icon', href: '/static/icon.svg', type: 'image/svg+xml', sizes: 'any' },
                { rel: 'apple-touch-icon', href: '/static/apple-touch-icon.png' },
            ]);
            assert.sameDeepMembers(
                [...manifestIcons],
                [
                    { src: '/static/icon-192.png', sizes: '192x192', type: 'image/png', purpose: 'any' },
                    { src: '/static/icon-192.png', sizes: '192x192', type: 'image/png', purpose: 'monochrome' },
                    { src: '/static/icon-maskable-64.png', sizes: '64x64', type: 'image/png', purpose: 'maskable' },
                ],
            );
        }),
    );

    it.effect.each([
        { base: '/', folder: 'https://site.example/' },
        { base: '/static', folder: 'https://site.example/static/' },
        { base: 'https://cdn.example/icons', folder: 'https://cdn.example/icons/' },
        { base: 'https://cdn.example/icons/', folder: 'https://cdn.example/icons/' },
    ])(
        'links files of base $base in the folder $folder',
        Effect.fnUntraced(function* ({ base, folder }) {
            const { files, links, manifestIcons } = yield* webIcons(yield* MARK, { ...REQUEST, base });
            assert.sameMembers(
                Array.dedupe([...links.map(({ href }) => href), ...manifestIcons.map(({ src }) => src)].map((href) => new URL(href, 'https://site.example/page/').href)),
                Record.keys(files).map((name) => `${folder}${name}`),
            );
        }),
    );

    it.effect.each([0, 257])(
        'refuses a favicon of %d pixels a side, which no ICO states',
        Effect.fnUntraced(function* (size) {
            const refused = yield* Effect.flip(webIcons(yield* MARK, { ...REQUEST, sizes: { favicon: [256, size] } }));
            assert.deepStrictEqual(refused.reason, { _tag: 'Bounds', quantity: 'width', received: size, minimum: 1, maximum: 256 });
        }),
    );

    it.effect(
        'names its sizes where one is no whole pixel',
        Effect.fnUntraced(function* () {
            const refused = yield* Effect.flip(webIcons(yield* MARK, { ...REQUEST, sizes: { any: [64.5] } }));
            assert.deepStrictEqual(refused.reason, { _tag: 'Attribute', name: 'sizes' });
        }),
    );

    it.effect(
        'paints raster files in the light scheme and the SVG in both',
        Effect.fnUntraced(function* () {
            const icon = yield* MARK;
            const { files } = yield* webIcons(icon, REQUEST);
            const { width, height, channels, data } = decode(Option.getOrThrow(Record.get(files, 'apple-touch-icon.png')).bytes, { checkCrc: true });
            assert.deepStrictEqual([width, height, ...data.subarray(0, 3)], [180, 180, 255, 255, 255]);
            assert.deepStrictEqual([...data.subarray((90 * width + 90) * channels).subarray(0, 3)], [0, 0, 0]);
            const svg = new TextDecoder().decode(Option.getOrThrow(Record.get(files, 'icon.svg')).bytes);
            assert.match(svg, /color-scheme\s*:\s*light dark/v);
            assert.match(svg, /light-dark\(rgba\(0,\s*0,\s*0\),\s*rgba\(255,\s*255,\s*255\)\)/v);
            assert.deepStrictEqual(
                Result.getOrThrow(Ico.decode(Option.getOrThrow(Record.get(files, 'favicon.ico')).bytes)).images.map((image) => [image.width, image.height]),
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
            const { files } = yield* webIcons(yield* MARK, REQUEST);
            const { width, channels, data } = decode(Option.getOrThrow(Record.get(files, 'icon-maskable-64.png')).bytes, { checkCrc: true });
            const reaches = [...data].flatMap((value, index) => (index % channels === 0 && value < 0x80 ? [Math.hypot((Math.floor(index / channels) % width) + 0.5 - width / 2, Math.floor(index / channels / width) + 0.5 - width / 2)] : []));
            assert.isAbove(reaches.length, 0);
            assert.deepStrictEqual(
                reaches.filter((reach) => reach > (width * 2) / 5),
                [],
            );
        }),
    );
});
