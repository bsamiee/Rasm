import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it, vi } from '@effect/vitest';
import { TypographyError } from '@rasm/typography/errors';
import { Face } from '@rasm/typography/font/face';
import { Subset } from '@rasm/typography/font/subset';
import { Array, Effect, Layer, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { Font as OpenTypeFont, Glyph, Path, parse } from 'opentype.js';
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
    const font = new OpenTypeFont({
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

const extractVertices = (sfnt: Uint8Array, char: string): readonly (readonly [number, number])[] =>
    parse(sfnt.buffer.slice(sfnt.byteOffset, sfnt.byteOffset + sfnt.byteLength))
        .charToGlyph(char)
        .path.commands.flatMap((cmd) => ('x' in cmd && 'y' in cmd ? [[cmd.x, cmd.y] as const] : []));

const readHeadTimestamps = (sfnt: Uint8Array): { readonly created: bigint; readonly modified: bigint } => {
    const view = new DataView(sfnt.buffer, sfnt.byteOffset, sfnt.byteLength);
    const numTables = view.getUint16(4);
    const headEntry = Array.makeBy(numTables, (index) => {
        const at = 12 + index * 16;
        return { tag: String.fromCharCode(view.getUint8(at), view.getUint8(at + 1), view.getUint8(at + 2), view.getUint8(at + 3)), offset: view.getUint32(at + 8) };
    }).find(({ tag }) => tag === 'head');
    assert.isDefined(headEntry);
    return {
        created: view.getBigInt64(headEntry.offset + 20),
        modified: view.getBigInt64(headEntry.offset + 28),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('woff-lib@0.1.0 and opentype.js@2.0.0 workspace patch guards', () => {
    it.effect(
        'preserves exact glyf coordinates across all three WOFF2 triplet flag ranges (dx=256, dx/dy=17, dx/dy=300) and pads WOFF2 output to 4 bytes',
        Effect.fnUntraced(function* () {
            const vertices: Array.NonEmptyReadonlyArray<readonly [number, number]> = [
                [0, 0],
                [256, 0],
                [273, 17],
                [573, 317],
                [317, 317],
                [300, 300],
                [0, 0],
            ];
            const sfnt = makeGlyphFont({ createdTimestamp: 1_700_000_000, vertices });
            const originalVertices = extractVertices(sfnt, 'A');
            const encoded = woff2Encode(sfnt);
            const headerView = new DataView(encoded.buffer, encoded.byteOffset, encoded.byteLength);
            assert.strictEqual(headerView.getUint32(0), 0x77_4f_46_32);
            assert.strictEqual(encoded.byteLength % 4, 0);
            assert.strictEqual(headerView.getUint32(8), encoded.byteLength);
            const decoded = yield* Effect.promise(() => woff2Decode(encoded));
            assert.deepStrictEqual(extractVertices(decoded, 'A'), originalVertices);
        }),
    );

    it.effect.prop(
        'round-trips arbitrary TrueType glyf deltas through woff2Encode and woff2Decode with exact 4-byte alignment',
        {
            dx1: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 900 })),
            dx2: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 64 })),
            dy2: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 64 })),
            dx3: Schema.Int.check(Schema.isBetween({ minimum: 65, maximum: 768 })),
            dy3: Schema.Int.check(Schema.isBetween({ minimum: 65, maximum: 768 })),
        },
        Effect.fnUntraced(function* ({ dx1, dx2, dy2, dx3, dy3 }) {
            const sfnt = makeGlyphFont({
                createdTimestamp: 1_700_000_000,
                vertices: [
                    [0, 0],
                    [dx1, 0],
                    [dx1 + dx2, dy2],
                    [dx1 + dx2 + dx3, dy2 + dy3],
                    [0, dy2 + dy3],
                ],
            });
            const encoded = woff2Encode(sfnt);
            assert.strictEqual(encoded.byteLength % 4, 0);
            const decoded = yield* Effect.promise(() => woff2Decode(encoded));
            assert.deepStrictEqual(extractVertices(decoded, 'A'), extractVertices(sfnt, 'A'));
        }),
        { arbitrary: { runs: 25, seed: 4201 } },
    );

    it('writes head.modified from createdTimestamp in opentype.js so repeated builds at different wall times are byte-identical', () => {
        const vertices: Array.NonEmptyReadonlyArray<readonly [number, number]> = [
            [0, 0],
            [500, 0],
            [500, 700],
            [0, 700],
        ];
        vi.useFakeTimers();
        try {
            vi.setSystemTime(new Date('2025-01-01T00:00:00Z'));
            const first = makeGlyphFont({ createdTimestamp: 1_700_000_000, vertices });
            vi.setSystemTime(new Date('2027-06-15T12:34:56Z'));
            const second = makeGlyphFont({ createdTimestamp: 1_700_000_000, vertices });
            assert.deepStrictEqual(first, second);
            const { created, modified } = readHeadTimestamps(first);
            assert.strictEqual(modified, created);
            assert.strictEqual(created, 1_700_000_000n + 2_082_844_800n);
        } finally {
            vi.useRealTimers();
        }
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
                assert.deepStrictEqual([...pinnedFace.codePoints].toSorted((a, b) => a - b), [0x48, 0x65, 0x6c, 0x6f]);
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
                assert.deepStrictEqual([...rangedFace.codePoints].toSorted((a, b) => a - b), [0x41, 0x42]);
                const wght = rangedFace.axes.find((axis) => axis.tag === 'wght');
                assert.isDefined(wght);
                assert.strictEqual(wght.min, 300);
                assert.strictEqual(wght.max, 600);
                assert.strictEqual(rangedFace.glyphCount, inter.glyphCount);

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
