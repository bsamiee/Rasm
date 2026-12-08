import { assert, describe, it, layer } from '@effect/vitest';
import { Icns } from '@rasm/iconography/containers/icns';
import { Ico } from '@rasm/iconography/containers/ico';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Renderer } from '@rasm/iconography/rendition/renderer.node';
import { Icon } from '@rasm/iconography/source/icon';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Box } from '@rasm/vector/box';
import { Effect, Layer, Path, Predicate } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(Renderer.layer.pipe(Layer.provideMerge(Path.layer)), Digest.layerWebCrypto), { excludeTestServices: true })('Containers', (live) => {
    live.effect(
        'round-trips PNG and 24/32-bit BMP-in-ICO, emits ICNS TOC, and rejects corrupt containers',
        Effect.fnUntraced(function* () {
            const [renderer, square, wide] = yield* Effect.all([
                Renderer,
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16"/></svg>').pipe(Effect.map(Icon.of)),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 24" fill="currentColor"><rect width="48" height="24"/></svg>').pipe(Effect.map(Icon.of)),
            ]);
            const [ico, wideIco] = yield* Effect.all([renderer.ico(square, { sizes: [16, 32, 256] }), renderer.ico(wide, { sizes: [16, 32] })]);
            const icoView = new DataView(ico.buffer, ico.byteOffset, ico.byteLength);
            assert.deepStrictEqual([icoView.getUint8(6 + 2 * 16), icoView.getUint8(6 + 2 * 16 + 1), icoView.getUint16(6 + 2 * 16 + 6, true)], [0, 0, 32]);
            const [decodedIco, decodedWide] = yield* Effect.all([Ico.decode(ico), Ico.decode(wideIco)]);
            assert.deepStrictEqual(
                decodedIco.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                    [256, 256],
                ],
            );
            assert.deepStrictEqual(
                decodedWide.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                ],
            );

            const decoded = yield* Ico.decode(
                Uint8Array.fromHex(
                    '00000100020002020000010020004000000026000000010200000100180038000000660000002800000002000000040000000100200000000000000000000000000000000000000000000000000090807040c0b0a0ff30201080605040ff00000000000000002800000001000000040000000100180000000000000000000000000000000000000000000000000000ff00000000ff000000000080000000',
                ),
            );
            assert.deepStrictEqual(
                decoded.map(({ png }) => [...decode(png, { checkCrc: true }).data]),
                [
                    [0x10, 0x20, 0x30, 0x80, 0x40, 0x50, 0x60, 0xff, 0x70, 0x80, 0x90, 0x40, 0xa0, 0xb0, 0xc0, 0xff],
                    [0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0x00, 0xff],
                ],
            );

            const overlapping = new Uint8Array(ico);
            new DataView(overlapping.buffer).setUint32(6 + 16 + 12, new DataView(ico.buffer).getUint32(6 + 12, true), true);
            const corruptCrc = new Uint8Array(ico);
            const firstOffset = new DataView(ico.buffer).getUint32(6 + 12, true);
            corruptCrc[firstOffset + 29] = (corruptCrc[firstOffset + 29] ?? 0) ^ 0xff;
            const [overlapErr, crcErr] = yield* Effect.all([Effect.flip(Ico.decode(overlapping)), Effect.flip(Ico.decode(corruptCrc))]);
            assert.deepStrictEqual([overlapErr.reason._tag, crcErr.reason._tag], ['Malformed', 'Malformed']);

            const icns = yield* renderer.icns(square, { types: ['icp4', 'icp5', 'ic11', 'ic08'] });
            assert.strictEqual(new TextDecoder().decode(icns.subarray(8, 12)), 'TOC ');
            const decodedIcns = yield* Icns.decode(icns);
            assert.deepStrictEqual(
                decodedIcns.entries.map(({ type }) => type),
                ['icp4', 'icp5', 'ic11', 'ic08'],
            );
            assert.deepStrictEqual(decodedIcns.entries[1]?.png, decodedIcns.entries[2]?.png);
            const badToc = new Uint8Array(icns);
            badToc[16] = 0x58;
            const flippedIdat = new Uint8Array(icns);
            flippedIdat[flippedIdat.byteLength - 14] = (flippedIdat[flippedIdat.byteLength - 14] ?? 0) ^ 0x01;
            const [tocErr, idatErr, badFrame] = yield* Effect.all([Effect.flip(Icns.decode(badToc)), Effect.flip(Icns.decode(flippedIdat)), Effect.flip(renderer.icns(square, { types: ['icp4'], frame: () => Frame.cases.Contain.make({ width: 32, height: 32 }) }))]);
            assert.deepStrictEqual([tocErr.reason._tag, idatErr.reason._tag, badFrame._tag === 'IconographyError' ? badFrame.reason._tag : badFrame._tag], ['Malformed', 'Malformed', 'Bounds']);
        }),
    );
});

describe(SpriteSheet, () => {
    it.effect(
        'hoists defs, scopes styles and keyframes, rewrites IDs without cross-symbol collisions, normalizes svg: prefix, and rejects invalid inputs',
        Effect.fnUntraced(
            function* () {
                const [a, ab, dotted, prefixed] = yield* Effect.all([
                    Master.parse(
                        [
                            '<svg xmlns="http://www.w3.org/2000/svg" id="rootA" viewBox="0 0 24 24" overflow="visible" style="stroke-linecap:round" fill="none" stroke="currentColor" stroke-width="2">',
                            '<style>svg { color: red; } :root { opacity: 0.9; } #rootA .accent { fill: url(#b-c); } @keyframes pulse { from { opacity: 0; } to { opacity: 1; } } .accent { animation: pulse 1s; }</style>',
                            '<defs><linearGradient id="b-c"><stop offset="0" stop-color="red"/></linearGradient><marker id="m"><path d="M0 0L4 4"/></marker></defs>',
                            '<title id="b">Icon A</title>',
                            '<path class="accent" aria-labelledby="b" marker-end="url(#m)" fill="url( #b-c )" d="M0 0h24v24H0z"/>',
                            '</svg>',
                        ].join(''),
                    ),
                    Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><linearGradient id="c"><stop offset="0" stop-color="blue"/></linearGradient></defs><rect fill="url(#c)" width="24" height="24"/></svg>'),
                    Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><style>#dot { fill: green; }</style><circle id="dot" cx="8" cy="8" r="4"/></svg>'),
                    Master.parse('<svg:svg xmlns:svg="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><svg:path d="M0 0h20v20H0z"/></svg:svg>'),
                ]);
                const sprite = yield* SpriteSheet.build({ a, 'a-b': ab, 'v1.2': dotted, ns: prefixed }, { prefix: 'ic-', optimize: true });
                assert.deepStrictEqual(sprite.symbols['a'], SpriteSymbol.make({ id: 'ic-a', viewBox: Box.make({ x: 0, y: 0, width: 24, height: 24 }) }));
                assert.deepStrictEqual([sprite.symbols['v1.2']?.href, sprite.symbols['v1.2']?.viewBox.toViewBox()], ['#ic-v1.2', '0 0 16 16']);
                assert.strictEqual(sprite.svg.includes('<svg:') || sprite.svg.includes('display:none'), false);
                assert.strictEqual(sprite.svg.includes('aria-hidden="true"'), true);
                const root = yield* Master.parseSvgRoot(sprite.svg, 'sprite');
                const nodes = Master.descendants(root);
                const [defsEl, extraDefs] = nodes.filter((el) => el.localName === 'defs');
                assert.strictEqual(defsEl !== undefined && extraDefs === undefined && root.children.includes(defsEl), true);
                const symbols = nodes.filter((el) => el.localName === 'symbol');
                assert.strictEqual(symbols.length, 4);
                const allIds = nodes.map((el) => el.attributes['id']).filter((id): id is string => id !== undefined && id.length > 0);
                assert.strictEqual(new Set(allIds).size, allIds.length);
                const symA = symbols.find((el) => el.attributes['id'] === 'ic-a');
                const pathA = symA === undefined ? undefined : Master.descendants(symA).find((el) => el.localName === 'path');
                assert.deepStrictEqual([symA?.attributes['overflow'], symA?.attributes['stroke']], ['visible', 'currentColor']);
                assert.deepStrictEqual([pathA?.attributes['fill'], pathA?.attributes['marker-end'], pathA?.attributes['aria-labelledby']], ['url(#_s0_b-c)', 'url(#_s0_m)', '_s0_b']);
                assert.strictEqual(allIds.includes('_s0_b-c') && allIds.includes('_s0_m') && allIds.includes('_s0_b'), true);
                const styles = nodes
                    .filter((el) => el.localName === 'style')
                    .map((element) => element.children.filter(Predicate.isString).join(''))
                    .join('\n');
                assert.strictEqual(styles.includes('#ic-a{') && styles.includes(String.raw`#ic-v1\.2`) && styles.includes('@keyframes _s0_pulse') && styles.includes('animation:_s0_pulse 1s') && !styles.includes('svg{'), true);

                const [empty, badPrefix] = yield* Effect.all([Effect.flip(SpriteSheet.build({})), Effect.flip(SpriteSheet.build({ star: a }, { prefix: '1bad' }))]);
                assert.deepStrictEqual([empty.reason._tag, badPrefix.reason._tag], ['Missing', 'Attribute']);
            },
            Effect.provide(Layer.merge(Digest.layerWebCrypto, Path.layer)),
        ),
    );
});
