import { assert, describe, it, layer as withLayer } from '@effect/vitest';
import { Frame } from '@rasm/iconography/frame';
import { Master } from '@rasm/iconography/master';
import { Icns } from '@rasm/iconography/node/icns';
import { Ico } from '@rasm/iconography/node/ico';
import { Renderer } from '@rasm/iconography/node/renderer';
import { Sprite } from '@rasm/iconography/sprite';
import { Box } from '@rasm/vector/box';
import { Array, Effect, Layer, Option, Stream } from 'effect';
import { Digest } from 'effect/crypto';
import { Xml } from 'effect/encoding';
import { decode as decodePngBytes } from 'fast-png';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SQUARE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16"/></svg>';
const WIDE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 24" fill="currentColor"><rect width="48" height="24"/></svg>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isElement = (child: Xml.Element | string): child is Xml.Element => typeof child !== 'string';

const parseSvg = (svg: string) => Stream.make(svg).pipe(Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })), Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])), Stream.runHead, Effect.flatMap(Effect.fromOption));

const descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.filter(isElement).flatMap(descendants)];

const textOf = (element: Xml.Element): string => element.children.map((child) => (typeof child === 'string' ? child : textOf(child))).join('');

const buildBmpIco = (entries: readonly { readonly width: number; readonly height: number; readonly bpp: 24 | 32; readonly topToBottomRgba: readonly (readonly [number, number, number, number])[]; readonly andMaskTopRowBits?: readonly number[] }[]) => {
    const dibs = entries.map(({ width, height, bpp, topToBottomRgba, andMaskTopRowBits }) => {
        const xorStride = Math.ceil((width * (bpp / 8)) / 4) * 4;
        const andStride = Math.ceil(width / 32) * 4;
        const dib = new Uint8Array(40 + xorStride * height + andStride * height);
        const view = new DataView(dib.buffer);
        view.setUint32(0, 40, true);
        view.setInt32(4, width, true);
        view.setInt32(8, height * 2, true);
        view.setUint16(12, 1, true);
        view.setUint16(14, bpp, true);
        for (let y = 0; y < height; y += 1) {
            const bottomRow = height - 1 - y;
            for (let x = 0; x < width; x += 1) {
                const [r, g, b, a] = topToBottomRgba[y * width + x] ?? [0, 0, 0, 255];
                const offset = 40 + bottomRow * xorStride + x * (bpp / 8);
                dib[offset] = b;
                dib[offset + 1] = g;
                dib[offset + 2] = r;
                if (bpp === 32) {
                    dib[offset + 3] = a;
                }
            }
            const maskBit = andMaskTopRowBits?.[y] ?? 0;
            dib[40 + xorStride * height + bottomRow * andStride] = maskBit;
        }
        return dib;
    });
    const dirSize = 6 + entries.length * 16;
    const total = dirSize + dibs.reduce((sum, dib) => sum + dib.byteLength, 0);
    const ico = new Uint8Array(total);
    const view = new DataView(ico.buffer);
    view.setUint16(2, 1, true);
    view.setUint16(4, entries.length, true);
    let offset = dirSize;
    for (const [index, [entry, dib]] of Array.zip(entries, dibs).entries()) {
        const base = 6 + index * 16;
        view.setUint8(base, entry.width === 256 ? 0 : entry.width);
        view.setUint8(base + 1, entry.height === 256 ? 0 : entry.height);
        view.setUint16(base + 4, 1, true);
        view.setUint16(base + 6, entry.bpp, true);
        view.setUint32(base + 8, dib.byteLength, true);
        view.setUint32(base + 12, offset, true);
        ico.set(dib, offset);
        offset += dib.byteLength;
    }
    return ico;
};

// --- [TESTS] ---------------------------------------------------------------------------

withLayer(Layer.merge(Renderer.layer, Digest.layerWebCrypto), { excludeTestServices: true })('Containers', (live) => {
    live.effect(
        'round-trips PNG and 24/32-bit BMP-in-ICO, emits ICNS TOC, and rejects corrupt containers',
        Effect.fnUntraced(function* () {
            const [square, wide] = yield* Effect.all([Master.parse(SQUARE_SVG), Master.parse(WIDE_SVG)]);
            const [ico, wideIco] = yield* Effect.all([Ico.render(square, { sizes: [16, 32, 256] }), Ico.render(wide, { sizes: [16, 32] })]);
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

            const bmpIco = buildBmpIco([
                {
                    width: 2,
                    height: 2,
                    bpp: 32,
                    topToBottomRgba: [
                        [0x10, 0x20, 0x30, 0x80],
                        [0x40, 0x50, 0x60, 0xff],
                        [0x70, 0x80, 0x90, 0x40],
                        [0xa0, 0xb0, 0xc0, 0xff],
                    ],
                },
                {
                    width: 1,
                    height: 2,
                    bpp: 24,
                    topToBottomRgba: [
                        [0xff, 0x00, 0x00, 0xff],
                        [0x00, 0xff, 0x00, 0xff],
                    ],
                    andMaskTopRowBits: [0x80, 0x00],
                },
            ]);
            const [bmp32, bmp24] = yield* Ico.decode(bmpIco);
            assert.notStrictEqual(bmp24, undefined);
            const png32 = decodePngBytes(bmp32.png, { checkCrc: true });
            const png24 = decodePngBytes(bmp24?.png ?? new Uint8Array(), { checkCrc: true });
            assert.deepStrictEqual([...png32.data], [0x10, 0x20, 0x30, 0x80, 0x40, 0x50, 0x60, 0xff, 0x70, 0x80, 0x90, 0x40, 0xa0, 0xb0, 0xc0, 0xff]);
            assert.deepStrictEqual([...png24.data], [0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0x00, 0xff]);

            const overlapping = new Uint8Array(ico);
            new DataView(overlapping.buffer).setUint32(6 + 16 + 12, new DataView(ico.buffer).getUint32(6 + 12, true), true);
            const corruptCrc = new Uint8Array(ico);
            const firstOffset = new DataView(ico.buffer).getUint32(6 + 12, true);
            corruptCrc[firstOffset + 29] = (corruptCrc[firstOffset + 29] ?? 0) ^ 0xff;
            const [overlapErr, crcErr] = yield* Effect.all([Effect.flip(Ico.decode(overlapping)), Effect.flip(Ico.decode(corruptCrc))]);
            assert.deepStrictEqual([overlapErr.reason._tag, crcErr.reason._tag], ['Unreadable', 'Unreadable']);

            const icns = yield* Icns.render(square, { types: ['icp4', 'icp5', 'ic11', 'ic08'] });
            assert.strictEqual(new TextDecoder().decode(icns.subarray(8, 12)), 'TOC ');
            const decodedIcns = yield* Icns.decode(icns);
            assert.deepStrictEqual(
                decodedIcns.map(({ type, size }) => [type, size]),
                [
                    ['icp4', 16],
                    ['icp5', 32],
                    ['ic11', 32],
                    ['ic08', 256],
                ],
            );
            assert.deepStrictEqual(decodedIcns[1]?.png, decodedIcns[2]?.png);
            const badToc = new Uint8Array(icns);
            badToc[16] = 0x58;
            const flippedIdat = new Uint8Array(icns);
            flippedIdat[flippedIdat.byteLength - 14] = (flippedIdat[flippedIdat.byteLength - 14] ?? 0) ^ 0x01;
            const [tocErr, idatErr, badFrame] = yield* Effect.all([Effect.flip(Icns.decode(badToc)), Effect.flip(Icns.decode(flippedIdat)), Effect.flip(Icns.render(square, { types: ['icp4'], frame: () => Frame.cases.Contain.make({ width: 32, height: 32 }) }))]);
            assert.deepStrictEqual([tocErr.reason._tag, idatErr.reason._tag, badFrame.reason._tag], ['Unreadable', 'Unreadable', 'Unsupported']);
        }),
    );
});

describe(Sprite, () => {
    it.effect(
        'hoists defs, scopes styles and keyframes, rewrites IDs without cross-symbol collisions, normalizes svg: prefix, and rejects invalid inputs',
        Effect.fnUntraced(function* () {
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
            const sprite = yield* Sprite.build({ a, 'a-b': ab, 'v1.2': dotted, ns: prefixed }, { prefix: 'ic-', optimize: true });
            assert.strictEqual(Option.getOrUndefined(sprite.id('a')), 'ic-a');
            assert.strictEqual(Option.getOrUndefined(sprite.href('v1.2')), '#ic-v1.2');
            assert.deepStrictEqual(Option.getOrUndefined(sprite.ref('a')), { id: 'ic-a', href: '#ic-a', viewBox: '0 0 24 24' });
            assert.deepStrictEqual(sprite.refs()['v1.2'], { id: 'ic-v1.2', href: '#ic-v1.2', viewBox: '0 0 16 16' });
            assert.deepStrictEqual(sprite.symbols['a'], Box.of(0, 0, 24, 24));
            assert.strictEqual(sprite.svg.includes('<svg:') || sprite.svg.includes('display:none'), false);
            assert.strictEqual(sprite.svg.includes('aria-hidden="true"'), true);
            const root = yield* parseSvg(sprite.svg);
            const nodes = descendants(root);
            const [defsEl, extraDefs] = nodes.filter((el) => el.localName === 'defs');
            assert.strictEqual(defsEl !== undefined && extraDefs === undefined && root.children.includes(defsEl), true);
            const symbols = nodes.filter((el) => el.localName === 'symbol');
            assert.strictEqual(symbols.length, 4);
            const allIds = nodes.map((el) => el.attributes['id']).filter((id): id is string => id !== undefined && id.length > 0);
            assert.strictEqual(new Set(allIds).size, allIds.length);
            const symA = symbols.find((el) => el.attributes['id'] === 'ic-a');
            const pathA = symA === undefined ? undefined : descendants(symA).find((el) => el.localName === 'path');
            assert.deepStrictEqual([symA?.attributes['overflow'], symA?.attributes['stroke']], ['visible', 'currentColor']);
            assert.deepStrictEqual([pathA?.attributes['fill'], pathA?.attributes['marker-end'], pathA?.attributes['aria-labelledby']], ['url(#_s0_b-c)', 'url(#_s0_m)', '_s0_b']);
            assert.strictEqual(allIds.includes('_s0_b-c') && allIds.includes('_s0_m') && allIds.includes('_s0_b'), true);
            const styles = nodes
                .filter((el) => el.localName === 'style')
                .map(textOf)
                .join('\n');
            assert.strictEqual(styles.includes('#ic-a{') && styles.includes(String.raw`#ic-v1\.2`) && styles.includes('@keyframes _s0_pulse') && styles.includes('animation:_s0_pulse 1s') && !styles.includes('svg{'), true);

            const [empty, badPrefix] = yield* Effect.all([Effect.flip(Sprite.build({})), Effect.flip(Sprite.build({ star: a }, { prefix: '1bad' }))]);
            assert.deepStrictEqual([empty.reason._tag, badPrefix.reason._tag], ['Unsupported', 'Unsupported']);
        }, Effect.provide(Digest.layerWebCrypto)),
    );
});
