import { assert, it, vi } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Effect, Schema } from 'effect';
import { Blob } from 'harfbuzzjs';
import source subsetModule from 'harfbuzzjs/engine/harfbuzz-subset.wasm';
import { SubsetFlags, SubsetSets } from 'harfbuzzjs/engine/types';
import { Face } from 'harfbuzzjs/face';
import { Font } from 'harfbuzzjs/font';
import { Subsetter } from 'harfbuzzjs/subsetter';

// --- [FIXTURES] ------------------------------------------------------------------------

const SOURCE = syntheticFont();
const instantiate = Effect.promise(() => Subsetter.instantiate(subsetModule));
const owned = <A extends Disposable>(acquire: () => A | undefined) => Effect.sync(acquire).pipe(Effect.flatMap(Effect.fromNullishOr), Effect.acquireDisposable);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'maps glyphs 0 and 3 of a plan keeping é to 0 and 1, and é to source glyph 3, as hb-subset does',
    Effect.fnUntraced(function* () {
        const subsetter = yield* instantiate;
        const [face, input] = yield* Effect.all([owned(() => subsetter.createFace(SOURCE)), owned(() => subsetter.createInput())]);
        input.set(SubsetSets.UNICODE).add([0xe9]);
        const plan = yield* owned(() => subsetter.createPlan(face, input));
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
        const subsetter = yield* instantiate;
        const [face, input] = yield* Effect.all([owned(() => subsetter.createFace(SOURCE)), owned(() => subsetter.createInput())]);
        input.set(SubsetSets.UNICODE).add([0xe9]);
        const plan = yield* owned(() => subsetter.createPlan(face, input));
        input[Symbol.dispose]();
        face[Symbol.dispose]();
        yield* owned(() => subsetter.createFace(new Uint8Array(SOURCE.byteLength)));
        const subset = new Font(new Face(new Blob(yield* Effect.fromNullishOr(plan.execute()))));
        assert.deepStrictEqual([subset.face.collectUnicodes(), [0, 1].map((glyph) => subset.glyphHAdvance(glyph))], [Uint32Array.of(0xe9), [500, 550]]);
    }),
);

it.effect(
    'keeps the COLR layer glyph and CPAL palette of a kept color glyph, renumbered past a dropped glyph as hb-subset does',
    Effect.fnUntraced(function* () {
        const subsetter = yield* instantiate;
        const input = yield* owned(() => subsetter.createInput());
        input.set(SubsetSets.UNICODE).add([0x41]);
        const colored = syntheticFont({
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
        });
        const face = yield* owned(() => subsetter.createFace(colored));
        const subset = new Font(new Face(new Blob(yield* Effect.fromNullishOr(subsetter.subset(face, input)))));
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

it.effect(
    'releases a subset face, input, and plan once each however often each is disposed',
    Effect.fnUntraced(function* () {
        const subsetter = yield* instantiate;
        const released = (['hb_face_destroy', 'hb_subset_input_destroy', 'hb_subset_plan_destroy'] as const).map((name) => vi.spyOn(subsetter.memory.calls, name));
        const face = subsetter.createFace(SOURCE);
        const input = yield* Effect.fromNullishOr(subsetter.createInput());
        const plan = yield* Effect.fromNullishOr(subsetter.createPlan(face, input));
        [plan, plan, input, input, face, face].forEach((held) => held[Symbol.dispose]());
        assert.deepStrictEqual(
            released.map(({ mock }) => mock.calls),
            [[[face.ptr]], [[input.ptr]], [[plan.ptr]]],
        );
    }),
);

it.effect.each([
    { flags: SubsetFlags.RETAIN_GIDS, glyphs: 3, reason: 'glyph ids kept up to the last kept glyph' },
    { flags: SubsetFlags.RETAIN_GIDS | SubsetFlags.RETAIN_NUM_GLYPHS, glyphs: 4, reason: 'the glyph count of the font kept with them' },
])(
    'subsets a font of 4 glyphs to B in $glyphs glyphs, $reason',
    Effect.fnUntraced(function* ({ flags, glyphs }) {
        const subsetter = yield* instantiate;
        const [face, input] = yield* Effect.all([owned(() => subsetter.createFace(SOURCE)), owned(() => subsetter.createInput())]);
        input.set(SubsetSets.UNICODE).add([0x42]);
        input.setFlags(flags);
        assert.strictEqual(new Face(new Blob(yield* Effect.fromNullishOr(subsetter.subset(face, input)))).glyphCount(), glyphs);
    }),
);

it.effect.each([
    { values: [], expected: Uint32Array.of() },
    { values: [0x42, 0x41, 0x42], expected: Uint32Array.of(0x41, 0x42) },
    { values: ['kern', 'cvt'], expected: Uint32Array.of(0x63_76_74_20, 0x6b_65_72_6e) },
])(
    'reads a cleared set given $values as its values ascending, and as undefined while inverted',
    Effect.fnUntraced(function* ({ values, expected }) {
        const subsetter = yield* instantiate;
        const set = (yield* owned(() => subsetter.createInput())).set(SubsetSets.DROP_TABLE_TAG);
        set.clear();
        set.add(values);
        const plain = set.values();
        set.invert();
        const inverted = set.values();
        set.invert();
        assert.deepStrictEqual([plain, inverted, set.values()], [expected, undefined, expected]);
    }),
);

it.effect.each([
    { text: 'GSUB', tag: 0x47_53_55_42 },
    { text: 'cvt', tag: 0x63_76_74_20 },
    { text: 'kern2', tag: 0x6b_65_72_6e },
    { text: 'ab\0c', tag: 0x61_62_20_20 },
    { text: '', tag: 0 },
])(
    'holds "$text" as tag $tag as hb_tag_from_string does',
    Effect.fnUntraced(function* ({ text, tag }) {
        const subsetter = yield* instantiate;
        const set = (yield* owned(() => subsetter.createInput())).set(SubsetSets.DROP_TABLE_TAG);
        set.clear();
        set.add([text]);
        assert.deepStrictEqual(set.values(), Uint32Array.of(tag));
    }),
);

it.effect.prop(
    'packs printable ASCII into four big-endian bytes with a space for each missing character',
    { codes: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0x20, maximum: 0x7e }))).check(Schema.isBetweenLength(1, 5)) },
    Effect.fnUntraced(function* ({ codes }) {
        const subsetter = yield* instantiate;
        const set = (yield* owned(() => subsetter.createInput())).set(SubsetSets.DROP_TABLE_TAG);
        const bytes = Uint8Array.of(0x20, 0x20, 0x20, 0x20);
        bytes.set(codes.slice(0, bytes.length));
        set.clear();
        set.add([String.fromCharCode(...codes)]);
        assert.deepStrictEqual(set.values(), Uint32Array.of(new DataView(bytes.buffer).getUint32(0)));
    }),
);

it.effect(
    'grows its memory for a face larger than that memory and keeps set values read before',
    Effect.fnUntraced(function* () {
        const subsetter = yield* instantiate;
        const set = (yield* owned(() => subsetter.createInput())).set(SubsetSets.UNICODE);
        set.add([0x42]);
        set.add([0x41]);
        const values = set.values();
        const held = subsetter.memory.buffer.byteLength;
        yield* owned(() => subsetter.createFace(new Uint8Array(held)));
        set.delete([0x41]);
        set.add([0xe9]);
        assert.deepStrictEqual([subsetter.memory.buffer.byteLength > held, values, set.values()], [true, Uint32Array.of(0x41, 0x42), Uint32Array.of(0x42, 0xe9)]);
    }),
);
