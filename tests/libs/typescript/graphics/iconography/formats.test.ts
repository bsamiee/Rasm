import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer as withLayer } from '@effect/vitest';
import { Icns } from '@rasm/iconography/formats/icns';
import { Ico } from '@rasm/iconography/formats/ico';
import { Sprite } from '@rasm/iconography/formats/sprite';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Master } from '@rasm/iconography/source/master';
import { DOMParser, type Element, MIME_TYPE, Node, onErrorStopParsing } from '@xmldom/xmldom';
import { Effect, Layer, Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIVE_RENDERER = Layer.provideMerge(Renderer.layer, layer);
const SQUARE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect x="4" y="4" width="16" height="16"/></svg>';
const WIDE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 24" fill="currentColor"><rect width="48" height="24"/></svg>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseXml = (svg: string) => new DOMParser({ onError: onErrorStopParsing }).parseFromString(svg, MIME_TYPE.XML_SVG_IMAGE);

const isElement = (node: Node): node is Element => node.nodeType === Node.ELEMENT_NODE;

const buildTocIcns = (rawIcns: Uint8Array, includeVersion: boolean) => {
    const view = new DataView(rawIcns.buffer, rawIcns.byteOffset, rawIcns.byteLength);
    const records: { readonly tag: Uint8Array; readonly length: number }[] = [];
    let offset = 8;
    while (offset < rawIcns.byteLength) {
        const length = view.getUint32(offset + 4, false);
        records.push({ tag: rawIcns.slice(offset, offset + 4), length });
        offset += length;
    }
    const tocLength = 8 + records.length * 8;
    const versionLength = includeVersion ? 12 : 0;
    const total = rawIcns.byteLength + tocLength + versionLength;
    const out = new Uint8Array(total);
    const outView = new DataView(out.buffer);
    out.set(rawIcns.subarray(0, 4), 0);
    outView.setUint32(4, total, false);
    const encoder = new TextEncoder();
    out.set(encoder.encode('TOC '), 8);
    outView.setUint32(12, tocLength, false);
    let cursor = 16;
    for (const record of records) {
        out.set(record.tag, cursor);
        outView.setUint32(cursor + 4, record.length, false);
        cursor += 8;
    }
    if (includeVersion) {
        out.set(encoder.encode('icnV'), cursor);
        outView.setUint32(cursor + 4, 12, false);
        outView.setFloat32(cursor + 8, 12, false);
        cursor += 12;
    }
    out.set(rawIcns.subarray(8), cursor);
    return out;
};

// --- [TESTS] ---------------------------------------------------------------------------

withLayer(LIVE_RENDERER, { excludeTestServices: true })('Ico', (live) => {
    live.effect(
        'renders, encodes, and decodes PNG-in-ICO including 256px zero-byte encoding and non-square masters',
        Effect.fnUntraced(function* () {
            const [square, wide] = yield* Effect.all([Master.parse(SQUARE_SVG), Master.parse(WIDE_SVG)]);
            const ico = yield* Ico.render(square, { sizes: [16, 32, 256] });
            const view = new DataView(ico.buffer, ico.byteOffset, ico.byteLength);
            assert.strictEqual(view.getUint8(6 + 2 * 16), 0);
            assert.strictEqual(view.getUint8(6 + 2 * 16 + 1), 0);
            assert.strictEqual(view.getUint16(6 + 2 * 16 + 6, true), 32);
            const decoded = yield* Ico.decode(ico);
            assert.deepStrictEqual(
                decoded.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                    [256, 256],
                ],
            );
            const wideIco = yield* Ico.render(wide, { sizes: [16, 32] });
            const wideDecoded = yield* Ico.decode(wideIco);
            assert.deepStrictEqual(
                wideDecoded.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                ],
            );
        }),
    );

    live.effect(
        'rejects non-PNG entries, overlapping spans, and corrupt IHDR CRCs',
        Effect.fnUntraced(function* () {
            const square = yield* Master.parse(SQUARE_SVG);
            const ico = yield* Ico.render(square, { sizes: [16, 32] });
            const bmp = new Uint8Array(64);
            bmp.fill(0x28, 0, 1);
            const nonPng = yield* Effect.flip(Ico.encode([bmp], 'bmp.ico'));
            assert.deepStrictEqual([nonPng.reason._tag, nonPng.subject], ['Unsupported', 'bmp.ico']);
            const overlapping = new Uint8Array(ico);
            const view = new DataView(overlapping.buffer);
            view.setUint32(6 + 16 + 12, view.getUint32(6 + 12, true), true);
            const overlapErr = yield* Effect.flip(Ico.decode(overlapping, 'overlap.ico'));
            assert.deepStrictEqual([overlapErr.reason._tag, overlapErr.subject], ['Unreadable', 'overlap.ico']);
            const corruptCrc = new Uint8Array(ico);
            const firstOffset = new DataView(ico.buffer).getUint32(6 + 12, true);
            corruptCrc[firstOffset + 29] = (corruptCrc[firstOffset + 29] ?? 0) ^ 0xff;
            const crcErr = yield* Effect.flip(Ico.decode(corruptCrc, 'crc.ico'));
            assert.strictEqual(crcErr.reason._tag, 'Unreadable');
        }),
    );
});

withLayer(LIVE_RENDERER, { excludeTestServices: true })('Icns', (live) => {
    live.effect(
        'renders deduplicated 1x/2x sizes, round-trips ICNS with TOC and icnV, and rejects corrupt IDAT CRC',
        Effect.fnUntraced(function* () {
            const square = yield* Master.parse(SQUARE_SVG);
            const raw = yield* Icns.render(square, { types: ['icp4', 'icp5', 'ic11', 'ic08'] });
            const decoded = yield* Icns.decode(raw);
            assert.deepStrictEqual(
                decoded.map(({ type, size }) => [type, size]),
                [
                    ['icp4', 16],
                    ['icp5', 32],
                    ['ic11', 32],
                    ['ic08', 256],
                ],
            );
            assert.deepStrictEqual(decoded[1]?.png, decoded[2]?.png);
            const withMeta = buildTocIcns(raw, true);
            const decodedMeta = yield* Icns.decode(withMeta);
            assert.strictEqual(decodedMeta.length, 4);
            const badToc = new Uint8Array(withMeta);
            badToc[16] = 0x58;
            const tocErr = yield* Effect.flip(Icns.decode(badToc, 'bad-toc.icns'));
            assert.strictEqual(tocErr.reason._tag, 'Unreadable');
            const flippedIdat = new Uint8Array(raw);
            flippedIdat[flippedIdat.byteLength - 14] = (flippedIdat[flippedIdat.byteLength - 14] ?? 0) ^ 0x01;
            const idatErr = yield* Effect.flip(Icns.decode(flippedIdat, 'bad-idat.icns'));
            assert.strictEqual(idatErr.reason._tag, 'Unreadable');
            const badFrame = yield* Effect.flip(Icns.render(square, { types: ['icp4'], frame: () => Frame.cases.Contain.make({ width: 32, height: 32 }) }));
            assert.strictEqual(badFrame.reason._tag, 'Unsupported');
        }),
    );
});

describe(Sprite, () => {
    it.effect(
        'hoists defs, scopes styles, rewrites IDs without cross-symbol collisions, normalizes svg: prefix, and preserves root attributes',
        Effect.fnUntraced(function* () {
            const [a, ab, dotted, prefixed] = yield* Effect.all([
                Master.parse(
                    [
                        '<svg xmlns="http://www.w3.org/2000/svg" id="rootA" viewBox="0 0 24 24" overflow="visible" style="stroke-linecap:round" fill="none" stroke="currentColor" stroke-width="2">',
                        '<style>svg { color: red; } :root { opacity: 0.9; } #rootA .accent { fill: url(#b-c); } @keyframes pulse { from { opacity: 0; } to { opacity: 1; } } .accent { animation: pulse 1s; }</style>',
                        '<defs><linearGradient id="b-c"><stop offset="0" stop-color="red"/></linearGradient><marker id="m"><path d="M0 0L4 4"/></marker></defs>',
                        '<title id="b">Icon A</title>',
                        '<path class="accent" aria-labelledby="b" marker="url(#m)" fill="url( #b-c )" d="M0 0h24v24H0z"/>',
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
            assert.strictEqual(sprite.svg.includes('display:none'), false);
            assert.strictEqual(sprite.svg.includes('aria-hidden="true"'), true);
            assert.strictEqual(sprite.svg.includes('<svg:'), false);
            const doc = parseXml(sprite.svg);
            const root = doc.documentElement;
            assert.notStrictEqual(root, null);
            const defs = doc.getElementsByTagName('defs');
            assert.strictEqual(defs.length, 1);
            assert.strictEqual(defs.item(0)?.parentNode, root);
            const symbols = doc.getElementsByTagName('symbol');
            assert.strictEqual(symbols.length, 4);
            const allIds: string[] = [];
            const walkIds = (node: Node) => {
                if (isElement(node)) {
                    const id = node.getAttribute('id');
                    if (id !== null && id.length > 0) {
                        allIds.push(id);
                    }
                }
                for (let i = 0; i < node.childNodes.length; i += 1) {
                    const child = node.childNodes.item(i);
                    if (child !== null) {
                        walkIds(child);
                    }
                }
            };
            if (root !== null) {
                walkIds(root);
            }
            assert.strictEqual(new Set(allIds).size, allIds.length);
            const symA = Array.from({ length: symbols.length }, (_, i) => symbols.item(i)).find((el) => el?.getAttribute('id') === 'ic-a');
            assert.strictEqual(symA?.getAttribute('overflow'), 'visible');
            assert.strictEqual(symA?.getAttribute('stroke'), 'currentColor');
            const styles = Array.from({ length: doc.getElementsByTagName('style').length }, (_, i) => doc.getElementsByTagName('style').item(i)?.textContent ?? '').join('\n');
            assert.strictEqual(styles.includes('#ic-a{'), true);
            assert.strictEqual(styles.includes(String.raw`#ic-v1\.2`), true);
            assert.strictEqual(styles.includes('@keyframes _s'), true);
            assert.strictEqual(styles.includes('svg{'), false);
        }),
    );

    it.effect(
        'rejects empty master sets and invalid prefixes',
        Effect.fnUntraced(function* () {
            const master = yield* Master.parse(SQUARE_SVG);
            const empty = yield* Effect.flip(Sprite.build({}));
            const badPrefix = yield* Effect.flip(Sprite.build({ star: master }, { prefix: '1bad' }));
            assert.deepStrictEqual([empty.reason._tag, badPrefix.reason._tag], ['Unsupported', 'Unsupported']);
        }),
    );
});
