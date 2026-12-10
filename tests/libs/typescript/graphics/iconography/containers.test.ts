import { assert, it } from '@effect/vitest';
import { Icns } from '@rasm/iconography/containers/icns';
import { Ico } from '@rasm/iconography/containers/ico';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Master } from '@rasm/iconography/source/master';
import { Array, Effect, Layer, Option, Path } from 'effect';
import { Digest } from 'effect/crypto';
import { decode, encode } from 'fast-png';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RENDERER_LAYER = Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(Path.layer)), Digest.layerWebCrypto);
const SOLID_24 = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16"/></svg>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const solidPng = (width: number, height = width, rgba: readonly [number, number, number, number] = [0x11, 0x22, 0x33, 0xff]) =>
    encode({
        width,
        height,
        depth: 8,
        channels: 4,
        data: Uint8Array.from(Array.makeBy(width * height, () => rgba).flat()),
    });

const bmpIco = ({ width, height, bpp, dibPayload }: { readonly width: number; readonly height: number; readonly bpp: number; readonly dibPayload: Uint8Array }) => {
    const header = new Uint8Array(22);
    const view = new DataView(header.buffer);
    view.setUint16(2, 1, true);
    view.setUint16(4, 1, true);
    view.setUint8(6, width % 256);
    view.setUint8(7, height % 256);
    view.setUint16(10, 1, true);
    view.setUint16(12, bpp, true);
    view.setUint32(14, dibPayload.byteLength, true);
    view.setUint32(18, 22, true);
    const out = new Uint8Array(22 + dibPayload.byteLength);
    out.set(header, 0);
    out.set(dibPayload, 22);
    return out;
};

const dibHeader = ({ width, rawHeight, bpp, compression = 0, colorsUsed = 0 }: { readonly width: number; readonly rawHeight: number; readonly bpp: number; readonly compression?: number; readonly colorsUsed?: number }) => {
    const bytes = new Uint8Array(40);
    const view = new DataView(bytes.buffer);
    view.setUint32(0, 40, true);
    view.setInt32(4, width, true);
    view.setInt32(8, rawHeight, true);
    view.setUint16(12, 1, true);
    view.setUint16(14, bpp, true);
    view.setUint32(16, compression, true);
    view.setUint32(32, colorsUsed, true);
    return bytes;
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(RENDERER_LAYER, { excludeTestServices: true })('ICO container', (suite) => {
    suite.effect('round-trips PNG-backed ICO including 256px zero-byte encoding and rejects corrupt containers', () =>
        Effect.gen(function* () {
            const [renderer, square, wide] = yield* Effect.all([Renderer, Master.parse(SOLID_24).pipe(Effect.map((m) => Icon.of(m))), Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 24" fill="currentColor"><rect width="48" height="24"/></svg>').pipe(Effect.map((m) => Icon.of(m)))]);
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

            const overlapping = new Uint8Array(ico);
            new DataView(overlapping.buffer).setUint32(6 + 16 + 12, icoView.getUint32(6 + 12, true), true);
            const corruptCrc = new Uint8Array(ico);
            const firstOffset = icoView.getUint32(6 + 12, true);
            corruptCrc[firstOffset + 29] = (corruptCrc[firstOffset + 29] ?? 0) ^ 0xff;

            const [overlapErr, crcErr, dupErr, boundsErr] = yield* Effect.all([Effect.flip(Ico.decode(overlapping)), Effect.flip(Ico.decode(corruptCrc)), Effect.flip(Ico.encode([solidPng(16), solidPng(16)])), Effect.flip(Ico.encode([solidPng(300)]))]);
            assert.strictEqual(overlapErr.reason._tag, 'Malformed');
            assert.strictEqual(crcErr.reason._tag, 'Malformed');
            assert.deepStrictEqual(dupErr.reason, { _tag: 'Conflict', key: '16x16' });
            assert.deepStrictEqual(boundsErr.reason, { _tag: 'Bounds', quantity: 'width', received: 300, minimum: 1, maximum: 256 });
        }),
    );

    suite.effect('decodes 32-bit BGRA, 24-bit BGR, and zero-alpha AND-mask fallback', () =>
        Effect.gen(function* () {
            const hexFixture = yield* Ico.decode(
                Uint8Array.fromHex(
                    '00000100020002020000010020004000000026000000010200000100180038000000660000002800000002000000040000000100200000000000000000000000000000000000000000000000000090807040c0b0a0ff30201080605040ff00000000000000002800000001000000040000000100180000000000000000000000000000000000000000000000000000ff00000000ff000000000080000000',
                ),
            );
            assert.deepStrictEqual(
                hexFixture.map(({ png }) => [...decode(png, { checkCrc: true }).data]),
                [
                    [0x10, 0x20, 0x30, 0x80, 0x40, 0x50, 0x60, 0xff, 0x70, 0x80, 0x90, 0x40, 0xa0, 0xb0, 0xc0, 0xff],
                    [0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0x00, 0xff],
                ],
            );

            const zeroAlphaDib = new Uint8Array(40 + 8 + 4);
            zeroAlphaDib.set(dibHeader({ width: 2, rawHeight: -2, bpp: 32 }), 0);
            zeroAlphaDib.set([0x33, 0x22, 0x11, 0x00, 0x66, 0x55, 0x44, 0x00], 40);
            zeroAlphaDib.set([0x40, 0x00, 0x00, 0x00], 48);
            const zeroAlpha = yield* Ico.decode(bmpIco({ width: 2, height: 1, bpp: 32, dibPayload: zeroAlphaDib }));
            assert.deepStrictEqual([...decode(Option.getOrThrow(Array.head(zeroAlpha)).png, { checkCrc: true }).data], [0x11, 0x22, 0x33, 0xff, 0x44, 0x55, 0x66, 0x00]);

            const compressedDib = new Uint8Array(40 + 8);
            compressedDib.set(dibHeader({ width: 1, rawHeight: 2, bpp: 32, compression: 3 }), 0);
            const badCompression = yield* Effect.flip(Ico.decode(bmpIco({ width: 1, height: 1, bpp: 32, dibPayload: compressedDib })));
            assert.deepStrictEqual(badCompression.reason, { _tag: 'Unsupported', format: 'bmp', variant: 'compression 3' });

            const oobPaletteDib = new Uint8Array(40 + 4 + 4 + 4);
            oobPaletteDib.set(dibHeader({ width: 1, rawHeight: 2, bpp: 8, colorsUsed: 1 }), 0);
            oobPaletteDib.set([5, 0, 0, 0], 44);
            const badPalette = yield* Effect.flip(Ico.decode(bmpIco({ width: 1, height: 1, bpp: 8, dibPayload: oobPaletteDib })));
            assert.deepStrictEqual(badPalette.reason, { _tag: 'Malformed', format: 'bmp' });
        }),
    );
});

it.effect.each([
    { bpp: 1, palette: [0, 0, 255, 0, 255, 0, 0, 0], packed: [0x40, 0, 0, 0] },
    { bpp: 2, palette: [0, 0, 255, 0, 255, 0, 0, 0], packed: [0x10, 0, 0, 0] },
    { bpp: 4, palette: [0, 0, 255, 0, 255, 0, 0, 0], packed: [0x01, 0, 0, 0] },
    { bpp: 8, palette: [0, 0, 255, 0, 255, 0, 0, 0], packed: [0x00, 0x01, 0, 0] },
    { bpp: 16, palette: [], packed: [0x00, 0x7c, 0x1f, 0x00] },
])('decodes red and blue pixels packed at $bpp bits per pixel', ({ bpp, palette, packed }) =>
    Effect.gen(function* () {
        const dib = Uint8Array.from([...dibHeader({ width: 2, rawHeight: 2, bpp, colorsUsed: palette.length / 4 }), ...palette, ...packed, 0, 0, 0, 0]);
        const entries = yield* Ico.decode(bmpIco({ width: 2, height: 1, bpp, dibPayload: dib }));
        const decoded = decode(Option.getOrThrow(Array.head(entries)).png, { checkCrc: true });
        assert.deepStrictEqual([...decoded.data], [255, 0, 0, 255, 0, 0, 255, 255]);
    }),
);

it.effect.each([
    { rawHeight: -4, rows: [0, 0, 255, 0, 255, 0, 0, 0] },
    { rawHeight: 4, rows: [255, 0, 0, 0, 0, 0, 255, 0] },
])('decodes vertical rows with signed height $rawHeight', ({ rawHeight, rows }) =>
    Effect.gen(function* () {
        const dib = Uint8Array.from([...dibHeader({ width: 1, rawHeight, bpp: 24 }), ...rows, 0, 0, 0, 0, 0, 0, 0, 0]);
        const entries = yield* Ico.decode(bmpIco({ width: 1, height: 2, bpp: 24, dibPayload: dib }));
        const decoded = decode(Option.getOrThrow(Array.head(entries)).png, { checkCrc: true });
        assert.deepStrictEqual([...decoded.data], [255, 0, 0, 255, 0, 0, 255, 255]);
    }),
);

it.layer(RENDERER_LAYER, { excludeTestServices: true })('ICNS container', (suite) => {
    suite.effect('round-trips TOC, icnV version, and Opaque entries and rejects corrupt or mismatched payloads', () =>
        Effect.gen(function* () {
            const [renderer, square] = yield* Effect.all([Renderer, Master.parse(SOLID_24).pipe(Effect.map((m) => Icon.of(m)))]);
            const rendered = yield* renderer.icns(square, { types: ['icp4', 'icp5', 'ic11', 'ic08'] });
            assert.strictEqual(new TextDecoder().decode(rendered.subarray(8, 12)), 'TOC ');
            const decoded = yield* Icns.decode(rendered);
            assert.deepStrictEqual(
                decoded.entries.map(({ _tag }) => _tag),
                ['Image', 'Image', 'Image', 'Image'],
            );
            assert.deepStrictEqual(yield* decoded.encode(), rendered);

            const custom = Icns.make({
                entries: [Icns.Entry.cases.Image.make({ type: 'icp4', png: solidPng(16) }), Icns.Entry.cases.Opaque.make({ tag: 'info', bytes: Uint8Array.from([1, 2, 3, 4]) })],
                toc: false,
                version: 10.75,
            });
            const customBytes = yield* custom.encode();
            const customDecoded = yield* Icns.decode(customBytes);
            assert.isFalse(customDecoded.toc);
            assert.strictEqual(customDecoded.version, 10.75);
            assert.deepStrictEqual(customDecoded.entries, custom.entries);

            const badToc = new Uint8Array(rendered);
            badToc[16] = 0x58;
            const flippedIdat = new Uint8Array(rendered);
            flippedIdat[flippedIdat.byteLength - 14] = (flippedIdat[flippedIdat.byteLength - 14] ?? 0) ^ 0x01;
            const dupTag = Icns.make({ entries: [Icns.Entry.cases.Image.make({ type: 'icp4', png: solidPng(16) }), Icns.Entry.cases.Image.make({ type: 'icp4', png: solidPng(16) })] });

            const [tocErr, idatErr, badFrame, dupErr] = yield* Effect.all([Effect.flip(Icns.decode(badToc)), Effect.flip(Icns.decode(flippedIdat)), Effect.flip(renderer.icns(square, { types: ['icp4'], frame: () => Frame.cases.Contain.make({ width: 32, height: 32 }) })), Effect.flip(dupTag.encode())]);
            assert.deepStrictEqual([tocErr.reason._tag, idatErr.reason._tag, badFrame.reason._tag], ['Malformed', 'Malformed', 'Bounds']);
            assert.deepStrictEqual(dupErr.reason, { _tag: 'Conflict', key: 'icp4' });
        }),
    );
});
