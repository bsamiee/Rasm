import { assert, it } from '@effect/vitest';
import { Blob } from '@rasm/harfbuzz/blob';
import { Face } from '@rasm/harfbuzz/face';
import { Font } from '@rasm/harfbuzz/font';
import { Subsetter } from '@rasm/harfbuzz/subsetter';
import { SubsetFlags, SubsetSets } from '@rasm/harfbuzz/types';
import { sampleFont } from '@rasm/testing/sample-font';
import { Array, Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const SOURCE = sampleFont();

const opened = (file: Uint8Array | undefined) => Effect.map(Effect.fromNullishOr(file), (data) => new Font(new Face(new Blob(data))));
const owned = <A extends Disposable>(acquire: () => A | undefined) => Effect.sync(acquire).pipe(Effect.flatMap(Effect.fromNullishOr), Effect.acquireDisposable);

const keeping = Effect.fnUntraced(function* (codePoints: readonly number[], font: Uint8Array = SOURCE) {
    const subsetter = yield* Effect.promise(() => Subsetter.instantiate());
    const face = yield* owned(() => subsetter.createFace(font));
    const input = yield* owned(() => subsetter.createInput());
    const unicodes = input.set(SubsetSets.UNICODE);
    unicodes.add(codePoints);
    return { subsetter, face, input, unicodes };
});

const reopened = Effect.fnUntraced(function* <A extends Disposable & { readonly ptr: number }>(open: () => A | undefined, cut: (resource: A) => Uint8Array | undefined) {
    const several = Effect.all(Array.replicate(owned(open), 8));
    const [first, ...before] = yield* several;
    const expected = yield* Effect.fromNullishOr(cut(first));
    first[Symbol.dispose]();
    const second = yield* several;
    first[Symbol.dispose]();
    const live = [...before, ...second, ...(yield* several)];
    return { isAddressReused: second.some(({ ptr }) => ptr === first.ptr), addresses: new Set(live.map(({ ptr }) => ptr)).size, cuts: live.map(cut), expected };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'maps glyphs 0 and 3 of a plan keeping é to 0 and 1, and é to source glyph 3, as hb-subset does',
    Effect.fnUntraced(function* () {
        const { face, input } = yield* keeping([0xe9]);
        const plan = yield* owned(() => face.createPlan(input));
        assert.deepStrictEqual(
            [plan.oldToNewGlyphMapping(), plan.newToOldGlyphMapping(), plan.unicodeToOldGlyphMapping()],
            [
                new Map([
                    [0, 0],
                    [3, 1],
                ]),
                new Map([
                    [0, 0],
                    [1, 3],
                ]),
                new Map([[0xe9, 3]]),
            ],
        );
    }),
);

it.effect(
    'executes a plan after the face it planned from is destroyed and another face of its size is made',
    Effect.fnUntraced(function* () {
        const { subsetter, face, input } = yield* keeping([0xe9]);
        const plan = yield* owned(() => face.createPlan(input));
        input[Symbol.dispose]();
        face[Symbol.dispose]();
        yield* owned(() => subsetter.createFace(new Uint8Array(SOURCE.byteLength)));
        const subset = yield* opened(plan.execute());
        assert.deepStrictEqual([subset.face.collectUnicodes(), [0, 1].map((glyph) => subset.glyphHAdvance(glyph))], [Uint32Array.of(0xe9), [500, 550]]);
    }),
);

it.effect(
    'keeps the COLR layer glyph and CPAL palette of a kept color glyph, renumbered past a dropped glyph as hb-subset does',
    Effect.fnUntraced(function* () {
        const { face, input } = yield* keeping(
            [0x41],
            sampleFont({
                glyphs: [
                    { name: 'A', unicode: 0x41, advance: 600, right: 500, top: 700 },
                    { name: 'B', unicode: 0x42, advance: 650, right: 550, top: 700 },
                    { name: 'V', unicode: 0x56, advance: 700, right: 600, top: 700 },
                ],
                palettes: [['#cc2233', '#114488']],
                layers: new Map([
                    [
                        1,
                        [
                            { glyph: 1, paletteIndex: 0 },
                            { glyph: 3, paletteIndex: 1 },
                        ],
                    ],
                ]),
            }),
        );
        const subset = yield* opened(face.subset(input));
        assert.deepStrictEqual(
            [[0, 1, 2].map((glyph) => subset.glyphHAdvance(glyph)), subset.face.getGlyphColorLayers(1), subset.face.getColorPalettes()],
            [
                [500, 600, 700],
                [
                    { glyph: 1, colorIndex: 0 },
                    { glyph: 2, colorIndex: 1 },
                ],
                [
                    {
                        colors: [
                            { red: 0xcc, green: 0x22, blue: 0x33, alpha: 0xff },
                            { red: 0x11, green: 0x44, blue: 0x88, alpha: 0xff },
                        ],
                        flags: 0,
                    },
                ],
            ],
        );
    }),
);

it.effect.each([
    {
        kind: 'face',
        reopen: ({ subsetter, input }: Effect.Success<ReturnType<typeof keeping>>) =>
            reopened(
                () => subsetter.createFace(SOURCE),
                (face) => face.subset(input),
            ),
    },
    {
        kind: 'plan',
        reopen: ({ face, input }: Effect.Success<ReturnType<typeof keeping>>) =>
            reopened(
                () => face.createPlan(input),
                (plan) => plan.execute(),
            ),
    },
])(
    'disposes each $kind once, so the next one to take its address outlives a second disposal',
    Effect.fnUntraced(function* ({ reopen }) {
        const { isAddressReused, addresses, cuts, expected } = yield* reopen(yield* keeping([0x42]));
        assert.deepStrictEqual({ isAddressReused, addresses, cuts }, { isAddressReused: true, addresses: 23, cuts: Array.replicate(expected, 23) });
    }),
);

it.effect(
    'cuts the same file from a preprocessed face once its source is disposed',
    Effect.fnUntraced(function* () {
        const { face, input } = yield* keeping([0x42]);
        const expected = yield* Effect.fromNullishOr(face.subset(input));
        const preprocessed = yield* owned(() => face.preprocess());
        face[Symbol.dispose]();
        assert.deepStrictEqual(preprocessed.subset(input), expected);
    }),
);

it.effect(
    'writes a name into a subset, drops one, and refuses a Macintosh name past ASCII',
    Effect.fnUntraced(function* () {
        const { face, input } = yield* keeping([0x42], sampleFont({ names: { 1: 'Family', 2: 'Regular', 4: 'Family Regular' } }));
        assert.deepStrictEqual([input.overrideName(1, 'Źródło'), input.overrideName(4), input.overrideName(1, 'Źródło', { platform: 1, encoding: 0, language: 0 })], [true, true, false]);
        const { face: subset } = yield* opened(face.subset(input));
        assert.deepStrictEqual(
            subset.listNames().map(({ nameId, language }) => [nameId, subset.getName(nameId, language)]),
            [
                [1, 'Źródło'],
                [2, 'Regular'],
            ],
        );
    }),
);

it.effect.each([
    { range: { max: 700 }, expected: { min: 100, default: 400, max: 700 } },
    { range: { min: 500, default: 600 }, expected: { min: 500, default: 600, max: 900 } },
    { range: { min: 500 }, expected: { min: 500, default: 500, max: 900 } },
])(
    'keeps wght from 100 over 400 to 900 at $expected when asked for $range',
    Effect.fnUntraced(function* ({ range, expected }) {
        const { face, input } = yield* keeping([], sampleFont({ tables: { fvar: [1, 0, 16, 2, 1, 20, 0, 8, 'wght', 100, 0, 400, 0, 900, 0, 0, 256] } }));
        const before = input.getAxisRange('wght');
        assert.deepStrictEqual([input.setAxisRange(face, 'wght', range), input.setAxisRange(face, 'opsz', range)], [true, false]);
        assert.deepStrictEqual([before, input.getAxisRange('wght')], [undefined, expected]);
    }),
);

it.effect.each([
    { flags: SubsetFlags.RETAIN_GIDS, glyphs: 3, reason: 'glyph ids kept up to the last kept glyph' },
    { flags: SubsetFlags.RETAIN_GIDS | SubsetFlags.RETAIN_NUM_GLYPHS, glyphs: 4, reason: 'the glyph count of the font kept with them' },
])(
    'subsets a font of 4 glyphs to B in $glyphs glyphs, $reason',
    Effect.fnUntraced(function* ({ flags, glyphs }) {
        const { face, input } = yield* keeping([0x42]);
        input.setFlags(flags);
        const { face: subset } = yield* opened(face.subset(input));
        assert.strictEqual(subset.glyphCount(), glyphs);
    }),
);

it.effect.each([
    { values: [], expected: Uint32Array.of() },
    { values: [0x42, 0x41, 0x42], expected: Uint32Array.of(0x41, 0x42) },
    { values: ['kern', 'cvt'], expected: Uint32Array.of(0x63_76_74_20, 0x6b_65_72_6e) },
    { values: ['ab\0c'], expected: Uint32Array.of(0x61_62_20_20) },
    { values: [''], expected: Uint32Array.of(0) },
])(
    'reads a cleared set given $values as its values ascending, tags as hb_tag_from_string holds them, and as undefined while inverted',
    Effect.fnUntraced(function* ({ values, expected }) {
        const { unicodes } = yield* keeping([0x7a]);
        unicodes.clear();
        unicodes.add(values);
        const plain = unicodes.values();
        unicodes.invert();
        const inverted = unicodes.values();
        unicodes.invert();
        assert.deepStrictEqual([plain, inverted, unicodes.values()], [expected, undefined, expected]);
    }),
);

it.effect.prop(
    'packs printable ASCII into four big-endian bytes with a space for each missing character',
    { codes: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0x20, maximum: 0x7e }))).check(Schema.isBetweenLength(1, 5)) },
    Effect.fnUntraced(function* ({ codes }) {
        const { unicodes } = yield* keeping([]);
        const bytes = Uint8Array.of(0x20, 0x20, 0x20, 0x20);
        bytes.set(codes.slice(0, bytes.length));
        unicodes.add([String.fromCharCode(...codes)]);
        assert.deepStrictEqual(unicodes.values(), Uint32Array.of(new DataView(bytes.buffer).getUint32(0)));
    }),
);

it.effect(
    'keeps set values read before a face larger than its first memory moved it',
    Effect.fnUntraced(function* () {
        const { subsetter, unicodes } = yield* keeping([0x42, 0x41]);
        const values = unicodes.values();
        yield* owned(() => subsetter.createFace(new Uint8Array(2 ** 25)));
        unicodes.delete([0x41]);
        unicodes.add([0xe9]);
        assert.deepStrictEqual([values, unicodes.values()], [Uint32Array.of(0x41, 0x42), Uint32Array.of(0x42, 0xe9)]);
    }),
);
