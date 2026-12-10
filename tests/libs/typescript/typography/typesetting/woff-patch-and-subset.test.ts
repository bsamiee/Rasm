import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it, onTestFinished, vi } from '@effect/vitest';
import { TypographyError } from '@rasm/typography/errors';
import { Face } from '@rasm/typography/font/face';
import { Subset } from '@rasm/typography/font/subset';
import { Array, Effect, Layer, Option, Order, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { Font, Glyph, Path, parse } from 'opentype.js';
import { woff2Decode } from 'woff-lib/decode';
import { woff2Encode } from 'woff-lib/encode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const SOURCE_SERIF_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2'));
const SERVICES = Layer.merge(Face.layer(16).pipe(Layer.provide(Digest.layerWebCrypto)), Subset.layer);

// --- [OPERATIONS] ----------------------------------------------------------------------

const polygonPath = (vertices: Array.NonEmptyReadonlyArray<readonly [number, number]>): Path => {
    const path = new Path();
    const [[firstX, firstY], ...rest] = vertices;
    path.moveTo(firstX, firstY);
    rest.forEach(([x, y]) => {
        path.lineTo(x, y);
    });
    path.close();
    return path;
};

const makeGlyphFont = ({ createdTimestamp, vertices }: { readonly createdTimestamp: number; readonly vertices: Array.NonEmptyReadonlyArray<readonly [number, number]> }): Uint8Array => {
    const notdef = new Glyph({
        name: '.notdef',
        unicode: 0,
        advanceWidth: 500,
        path: polygonPath([
            [0, 0],
            [400, 0],
            [400, 600],
            [0, 600],
        ]),
    });
    const glyphA = new Glyph({ name: 'A', unicode: 0x41, advanceWidth: 1000, path: polygonPath(vertices) });
    const font = new Font({
        familyName: 'WoffPatchProbe',
        styleName: 'Regular',
        unitsPerEm: 1000,
        ascender: 800,
        descender: -200,
        createdTimestamp,
        glyphs: [notdef, glyphA],
    });
    return new Uint8Array(font.toArrayBuffer());
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('woff-lib@0.1.0 and opentype.js@2.0.0 workspace patch guards', () => {
    it.effect(
        'preserves TrueType glyph paths across WOFF2 triplet encoding and writes an aligned container',
        Effect.fnUntraced(function* () {
            const sfnt = yield* Effect.promise(() => woff2Decode(INTER_WOFF2));
            const view = new DataView(sfnt.buffer, sfnt.byteOffset, sfnt.byteLength);
            assert.strictEqual(view.getUint32(0), 0x00_01_00_00);
            const original = parse(sfnt.buffer.slice(sfnt.byteOffset, sfnt.byteOffset + sfnt.byteLength));
            const encoded = woff2Encode(sfnt);
            const header = new DataView(encoded.buffer, encoded.byteOffset, encoded.byteLength);
            assert.strictEqual(header.getUint32(0), 0x77_4f_46_32);
            assert.strictEqual(header.getUint32(8), encoded.byteLength);
            assert.strictEqual(encoded.byteLength % 4, 0);
            const decoded = yield* Effect.promise(() => woff2Decode(encoded));
            const roundtrip = parse(decoded.buffer.slice(decoded.byteOffset, decoded.byteOffset + decoded.byteLength));
            const characters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
            assert.deepStrictEqual(
                Array.fromIterable(characters).map((character) => ({ character, path: roundtrip.charToGlyph(character).path.commands })),
                Array.fromIterable(characters).map((character) => ({ character, path: original.charToGlyph(character).path.commands })),
            );
        }),
    );

    it('writes head.modified from createdTimestamp in opentype.js so repeated builds at different wall times are byte-identical', () => {
        const vertices: Array.NonEmptyReadonlyArray<readonly [number, number]> = [
            [0, 0],
            [500, 0],
            [500, 700],
            [0, 700],
        ];
        vi.useFakeTimers();
        onTestFinished(() => vi.useRealTimers());
        vi.setSystemTime(1_735_689_600_000);
        const first = makeGlyphFont({ createdTimestamp: 1_700_000_000, vertices });
        vi.setSystemTime(1_813_062_896_000);
        const second = makeGlyphFont({ createdTimestamp: 1_700_000_000, vertices });
        assert.deepStrictEqual(first, second);
        const view = new DataView(first.buffer, first.byteOffset, first.byteLength);
        const headEntry = Array.makeBy(view.getUint16(4), (index) => {
            const at = 12 + index * 16;
            return { tag: String.fromCharCode(view.getUint8(at), view.getUint8(at + 1), view.getUint8(at + 2), view.getUint8(at + 3)), offset: view.getUint32(at + 8) };
        }).find(({ tag }) => tag === 'head');
        assert.isDefined(headEntry);
        const created = view.getBigInt64(headEntry.offset + 20);
        assert.strictEqual(view.getBigInt64(headEntry.offset + 28), created);
        assert.strictEqual(created, 1_700_000_000n + 2_082_844_800n);
    });
});

describe('@rasm/typography Subset.file and Subset.slices', () => {
    it.layer(SERVICES, { excludeTestServices: true })('subsetting and unicode-range slicing', (methods) => {
        methods.effect(
            'subsets Inter by Text, Set, and All across sfnt and woff2 containers while pinning or restricting variable axes',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const textWoff2 = yield* Subset.file(
                    inter,
                    Subset.Plan.make({
                        unicodes: { _tag: 'Text', text: 'Hello' },
                        container: 'woff2',
                        axes: { wght: { _tag: 'Pinned', value: 700 } },
                    }),
                );
                assert.strictEqual(textWoff2.byteLength % 4, 0);
                const pinnedFace = yield* Face.open(Face.Source.make({ data: textWoff2 }));
                assert.deepStrictEqual(Array.sort(Array.fromIterable(pinnedFace.codePoints), Order.Number), [0x48, 0x65, 0x6c, 0x6f]);
                assert.strictEqual(pinnedFace.axes.length, 0);
                assert.strictEqual(pinnedFace.weight, 700);

                const rangedSfnt = yield* Subset.file(
                    inter,
                    Subset.Plan.make({
                        unicodes: { _tag: 'Set', codePoints: [0x41, 0x42] },
                        glyphIds: 'retain',
                        features: { _tag: 'Only', tags: ['kern'] },
                        axes: { wght: { _tag: 'Range', min: Option.some(300), default: Option.some(400), max: Option.some(600) } },
                        container: 'sfnt',
                    }),
                );
                const rangedFace = yield* Face.open(Face.Source.make({ data: rangedSfnt }));
                assert.deepStrictEqual(Array.sort(Array.fromIterable(rangedFace.codePoints), Order.Number), [0x41, 0x42]);
                const wght = rangedFace.axes.find((axis) => axis.tag === 'wght');
                assert.isDefined(wght);
                assert.strictEqual(wght.min, 300);
                assert.strictEqual(wght.max, 600);
                assert.strictEqual(Option.getOrThrow(rangedFace.glyph(0x41)), Option.getOrThrow(inter.glyph(0x41)));
                assert.strictEqual(Option.getOrThrow(rangedFace.glyph(0x42)), Option.getOrThrow(inter.glyph(0x42)));

                const badAxisError = yield* Effect.flip(
                    Subset.file(
                        inter,
                        Subset.Plan.make({
                            unicodes: { _tag: 'All' },
                            axes: { ZZZZ: { _tag: 'Pinned', value: 100 } },
                            container: 'sfnt',
                        }),
                    ),
                );
                assert.isTrue(Schema.is(TypographyError)(badAxisError));
                assert.strictEqual(badAxisError.reason._tag, 'Unsupported');
            }),
        );

        methods.effect(
            'slices face code points into script-grouped compact CSS unicode-range strings covering every code point',
            Effect.fnUntraced(function* () {
                const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
                const slices = Subset.slices(serif);
                const latin = slices.find((slice) => slice.script === 'Latn');
                assert.isDefined(latin);
                assert.include(latin.unicodeRange, 'U+0041-005A');
                const covered = new Set(slices.flatMap((slice) => slice.codePoints));
                assert.deepStrictEqual(covered, serif.codePoints);
            }),
        );
    });
});
