import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Ico } from '@rasm/iconography/containers/ico';
import { IconFont } from '@rasm/iconography/containers/icon-font';
import { Icon } from '@rasm/iconography/icon';
import { IconComposer } from '@rasm/iconography/platforms/apple';
import { ChromeIcons } from '@rasm/iconography/platforms/chrome';
import { WebIcons } from '@rasm/iconography/platforms/web';
import { Ink } from '@rasm/iconography/rendition/ink';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Effect, Layer, Option, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';
import { parse } from 'opentype.js';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RENDERER_LAYER = Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layerPosix)), Digest.layerWebCrypto);
const BLACK = Color.of(Color.gamuts.sRGB.space, [0, 0, 0]);
const WHITE = Color.of(Color.gamuts.sRGB.space, [1, 1, 1]);
const ACCENT_LIGHT = Color.of(Color.gamuts.sRGB.space, [0.1, 0.4, 0.9]);
const ACCENT_DARK = Color.of(Color.gamuts.sRGB.space, [0.4, 0.7, 1]);
const SCHEMES = { light: Theme.make({ color: BLACK, parts: { accent: { fill: ACCENT_LIGHT } } }), dark: Theme.make({ color: WHITE, parts: { accent: { fill: ACCENT_DARK } } }) } as const;
const MARK_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="2" y="2" width="10" height="20"/><rect class="accent" x="12" y="2" width="10" height="20"/></svg>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelAt = (png: Uint8Array, x: number, y: number) => {
    const img = decode(png, { checkCrc: true });
    const offset = (y * img.width + x) * img.channels;
    return { width: img.width, height: img.height, rgba: [...img.data.subarray(offset, offset + img.channels)] };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(RENDERER_LAYER, { excludeTestServices: true })('IconFont & opentype.js determinism patch', (suite) => {
    suite.effect('emits byte-identical deterministic OTF with head.modified === head.created, GSUB ligatures, and COLRv0/CPAL palettes', () =>
        Effect.gen(function* () {
            const renderer = yield* Renderer;
            const [homeInk, starInk] = yield* Effect.all([
                Master.parse(MARK_SVG).pipe(Effect.flatMap((m) => renderer.ink(Icon.of(m)))),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16"/></svg>').pipe(Effect.flatMap((m) => renderer.ink(Icon.of(m)))),
            ]);

            const first = yield* IconFont.build({ home: homeInk, star: starInk }, { family: 'RasmIcons', theme: SCHEMES, codepoints: { home: 0xe0_01, star: 0xe0_02 } });
            const second = yield* IconFont.build({ home: homeInk, star: starInk }, { family: 'RasmIcons', theme: SCHEMES, codepoints: { home: 0xe0_01, star: 0xe0_02 } });

            assert.deepStrictEqual(first.bytes, second.bytes);
            assert.deepStrictEqual(first.palettes, ['light', 'dark']);
            assert.strictEqual(Record.get(first.glyphs, 'home').pipe(Option.flatten, Option.getOrThrow), 0xe0_01);
            assert.strictEqual(Record.get(first.glyphs, 'star').pipe(Option.flatten, Option.getOrThrow), 0xe0_02);

            const parsed = parse(first.bytes.buffer.slice(first.bytes.byteOffset, first.bytes.byteOffset + first.bytes.byteLength));
            const head = Option.getOrThrow(Record.get(parsed.tables, 'head'));
            assert.strictEqual(head['modified'], head['created']);
            assert.strictEqual(head['created'], Date.UTC(1904, 0) / 1000);
            assert.strictEqual(parsed.getEnglishName('fontFamily'), 'RasmIcons');
            const ligatures = parsed.substitution.getLigatures('liga');
            assert.deepStrictEqual(
                new Set(ligatures.map(({ sub, by }) => `${sub.join(',')}→${by}`)),
                new Set(
                    (
                        [
                            ['home', 0xe0_01],
                            ['star', 0xe0_02],
                        ] as const
                    ).map(([name, point]) => `${Array.from(name, (char) => parsed.charToGlyphIndex(char)).join(',')}→${parsed.charToGlyphIndex(String.fromCodePoint(point))}`),
                ),
            );
            assert.deepStrictEqual(
                parsed.layers.get(parsed.charToGlyphIndex('\uE001')).map(({ paletteIndex }) => paletteIndex),
                [0xff_ff, 0],
            );
            assert.deepStrictEqual(parsed.palettes.getAll('bgra'), [[{ r: 26, g: 102, b: 230, a: 1 }], [{ r: 102, g: 179, b: 255, a: 1 }]]);
        }),
    );

    suite.effect('rejects empty family, invalid codepoints, conflicts, translucent currentColor, and paint servers', () =>
        Effect.gen(function* () {
            const box = Box.make({ x: 0, y: 0, width: 24, height: 24 });
            const rect = Region.of(Path.fromShape(Path.Shape.cases.Rect.make({ x: 4, y: 4, width: 16, height: 16 })));
            const validInk = Ink.make({ canvas: box, layers: [Ink.Layer.cases.Fill.make({ region: rect, paint: Ink.Paint.cases.Current.make({}), opacity: 1 })] });
            const translucentInk = Ink.make({ canvas: box, layers: [Ink.Layer.cases.Fill.make({ region: rect, paint: Ink.Paint.cases.Current.make({}), opacity: 0.5 })] });
            const serverInk = Ink.make({ canvas: box, layers: [Ink.Layer.cases.Fill.make({ region: rect, paint: Ink.Paint.cases.Server.make({ kind: 'linearGradient' }), opacity: 1 })] });

            const [emptyFamily, emptyGlyphs, badCodepoint, dupCodepoint, longName, translucentErr, serverErr] = yield* Effect.all([
                Effect.flip(IconFont.build({ ok: validInk }, { family: '', theme: SCHEMES.light })),
                Effect.flip(IconFont.build({}, { family: 'Icons', theme: SCHEMES.light })),
                Effect.flip(IconFont.build({ ok: validInk }, { family: 'Icons', theme: SCHEMES.light, codepoints: { ok: 0x00_41 } })),
                Effect.flip(IconFont.build({ a: validInk, b: validInk }, { family: 'Icons', theme: SCHEMES.light, codepoints: { a: 0xe0_01, b: 0xe0_01 } })),
                Effect.flip(IconFont.build({ ['a'.repeat(65)]: validInk }, { family: 'Icons', theme: SCHEMES.light })),
                Effect.flip(IconFont.build({ ok: translucentInk }, { family: 'Icons', theme: SCHEMES.light })),
                Effect.flip(IconFont.build({ ok: serverInk }, { family: 'Icons', theme: SCHEMES.light })),
            ]);
            assert.deepStrictEqual(emptyFamily.reason, { _tag: 'Attribute', name: 'family', value: '' });
            assert.deepStrictEqual(emptyGlyphs.reason, { _tag: 'Missing', names: ['glyph'] });
            assert.deepStrictEqual(badCodepoint.reason, { _tag: 'Attribute', name: 'codepoint', value: '65' });
            assert.deepStrictEqual(dupCodepoint.reason, { _tag: 'Conflict', key: String(0xe0_01) });
            assert.deepStrictEqual(longName.reason, { _tag: 'Bounds', quantity: 'ligature components', received: 65, minimum: 1, maximum: 64 });
            assert.deepStrictEqual(translucentErr.reason, { _tag: 'Unsupported', format: 'otf', variant: 'opacity' });
            assert.deepStrictEqual(serverErr.reason, { _tag: 'Unsupported', format: 'otf', variant: 'linearGradient' });
        }),
    );
});

it.layer(RENDERER_LAYER, { excludeTestServices: true })('Platform icon builders (Apple, Chrome, Web)', (suite) => {
    suite.effect('builds, serializes, and decodes Apple IconComposer bundles and codecs', () =>
        Effect.gen(function* () {
            const icon = Icon.of(yield* Master.parse(MARK_SVG));
            const bundle = yield* IconComposer.build(icon, { extent: 512, stroke: 0.08, theme: SCHEMES, background: { light: WHITE, dark: BLACK } });
            const files = yield* bundle.files();
            assert.isTrue(Record.has(files, 'icon.json'));
            assert.strictEqual(Record.keys(bundle.assets).length, 2);

            const decoded = yield* IconComposer.decode(files);
            assert.strictEqual(decoded.document.groups.length, 1);
            assert.strictEqual(decoded.document.groups[0]?.layers.length, 2);
            assert.strictEqual(decoded.document['fill-specializations']?.[0]?.appearance, 'dark');

            const p3 = yield* Schema.decodeEffect(IconComposer.Color)('display-p3:1,0,0,1');
            const encodedP3 = yield* Schema.encodeEffect(IconComposer.Color)(p3);
            assert.isTrue(encodedP3.startsWith('display-p3:'));
            const gray = yield* Schema.decodeEffect(IconComposer.Color)('gray:0.5,1');
            assert.closeTo(gray.coords[0] ?? 0, 0.5, 1e-6);

            const mixedStrokes = Icon.of(yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M2 6h20" fill="none" stroke="currentColor" stroke-width="1"/><path d="M2 18h20" fill="none" stroke="currentColor" stroke-width="3"/></svg>'));
            const [badExtent, mixedErr, missingJson] = yield* Effect.all([Effect.flip(IconComposer.build(icon, { extent: 0, stroke: 0.08 })), Effect.flip(IconComposer.build(mixedStrokes, { extent: 512, stroke: 0.08 })), Effect.flip(IconComposer.decode({}))]);
            assert.deepStrictEqual(badExtent.reason, { _tag: 'Attribute', name: 'extent', value: '0' });
            assert.deepStrictEqual(mixedErr.reason, { _tag: 'Conflict', key: 'stroke-width' });
            assert.deepStrictEqual(missingJson.reason, { _tag: 'Missing', names: ['icon.json'] });
        }),
    );

    suite.effect('builds Chrome extension icons with OpticalPad 96/128 store padding and path deduplication', () =>
        Effect.gen(function* () {
            const fullBleed = Icon.of(yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="0" y="0" width="24" height="24"/></svg>'));
            const built = yield* ChromeIcons.build(fullBleed, {
                theme: SCHEMES.light,
                icons: { '16': 'icons/16.png', '48': 'icons/shared.png', '128': 'icons/128.png' },
                action: { '32': 'icons/shared.png' },
            });
            assert.deepStrictEqual(Record.keys(built.files).sort(), ['icons/128.png', 'icons/16.png', 'icons/shared.png']);
            const shared = pixelAt(Option.getOrThrow(Record.get(built.files, 'icons/shared.png')), 0, 0);
            const storeCorner = pixelAt(Option.getOrThrow(Record.get(built.files, 'icons/128.png')), 0, 0);
            const storeCenter = pixelAt(Option.getOrThrow(Record.get(built.files, 'icons/128.png')), 64, 64);
            assert.deepStrictEqual([shared.width, shared.height], [48, 48]);
            assert.deepStrictEqual([storeCorner.width, storeCorner.height, storeCorner.rgba[3]], [128, 128, 0]);
            assert.strictEqual(storeCenter.rgba[3], 255);
            const storeLeftOutside = pixelAt(Option.getOrThrow(Record.get(built.files, 'icons/128.png')), 15, 64);
            const storeLeftInside = pixelAt(Option.getOrThrow(Record.get(built.files, 'icons/128.png')), 16, 64);
            assert.deepStrictEqual([storeLeftOutside.rgba[3], storeLeftInside.rgba[3]], [0, 255]);
        }),
    );

    suite.effect('builds WebIcons with favicon.ico, adaptive icon.svg, apple-touch-icon, and maskable manifest PNGs', () =>
        Effect.gen(function* () {
            const icon = Icon.of(yield* Master.parse(MARK_SVG));
            const web = yield* WebIcons.build(icon, {
                theme: SCHEMES,
                background: WHITE,
                sizes: { favicon: [16, 32], touch: 180, any: [192], maskable: [512], monochrome: [192] },
                base: '/static/',
            });
            assert.deepStrictEqual(Record.keys(web.files).sort(), ['apple-touch-icon.png', 'favicon.ico', 'icon-192.png', 'icon-maskable-512.png', 'icon.svg']);
            assert.strictEqual(Option.getOrThrow(Record.get(web.files, 'favicon.ico')).type, 'image/x-icon');
            assert.strictEqual(Option.getOrThrow(Record.get(web.files, 'icon.svg')).type, 'image/svg+xml');
            assert.strictEqual(web.links.length, 3);
            assert.strictEqual(web.manifest.length, 3);
            assert.isTrue(web.manifest.some(({ purpose, sizes, src }) => purpose === 'maskable' && sizes === '512x512' && src === '/static/icon-maskable-512.png'));

            const icoEntries = yield* Ico.decode(Option.getOrThrow(Record.get(web.files, 'favicon.ico')).bytes);
            assert.deepStrictEqual(
                icoEntries.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                ],
            );
            const maskableCorner = pixelAt(Option.getOrThrow(Record.get(web.files, 'icon-maskable-512.png')).bytes, 0, 0);
            assert.deepStrictEqual([maskableCorner.width, maskableCorner.height, ...maskableCorner.rgba], [512, 512, 255, 255, 255, 255]);
        }),
    );
});
