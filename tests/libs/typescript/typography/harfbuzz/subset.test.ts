import { assert, it, vi } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Effect } from 'effect';
import { Blob } from 'harfbuzzjs';
import source subsetModule from 'harfbuzzjs/engine/harfbuzz-subset.wasm';
import { Face } from 'harfbuzzjs/face';
import { Font } from 'harfbuzzjs/font';
import { SubsetFace, SubsetInput, SubsetPlan, SubsetSets, Subsetter } from 'harfbuzzjs/subset';

// --- [FIXTURES] ------------------------------------------------------------------------

const SOURCE = syntheticFont();
const instantiate = Effect.promise(() => Subsetter.instantiate(subsetModule));
const owned = <A extends { readonly destroy: () => void }>(acquire: () => A | undefined) => Effect.acquireRelease(Effect.flatMap(Effect.sync(acquire), Effect.fromNullishOr), ({ destroy }) => Effect.sync(destroy));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'maps glyphs 0 and 3 of a plan keeping é to 0 and 1, and é to source glyph 3, as hb-subset does',
    Effect.fnUntraced(function* () {
        const subsetter = yield* instantiate;
        const [face, input] = yield* Effect.all([owned(() => subsetter.createFace(SOURCE)), owned(() => subsetter.createInput())]);
        input.set(SubsetSets.UNICODE).add(0xe9);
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
        input.set(SubsetSets.UNICODE).add(0xe9);
        const plan = yield* owned(() => subsetter.createPlan(face, input));
        input.destroy();
        face.destroy();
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
        input.set(SubsetSets.UNICODE).add(0x41);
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
    'releases a subset face, input, and plan once each however often each is destroyed',
    Effect.fnUntraced(function* () {
        const { wasm } = yield* instantiate;
        const counted = { ...wasm };
        const destroyFace = vi.spyOn(counted, 'hb_face_destroy');
        const destroyInput = vi.spyOn(counted, 'hb_subset_input_destroy');
        const destroyPlan = vi.spyOn(counted, 'hb_subset_plan_destroy');
        const face = new SubsetFace(counted, SOURCE, 0);
        const input = new SubsetInput(counted, counted.hb_subset_input_create_or_fail());
        const plan = new SubsetPlan(counted, counted.hb_subset_plan_create_or_fail(face.ptr, input.ptr));
        plan.destroy();
        plan.destroy();
        input.destroy();
        input.destroy();
        face.destroy();
        face.destroy();
        assert.deepStrictEqual([destroyFace.mock.calls, destroyInput.mock.calls, destroyPlan.mock.calls], [[[face.ptr]], [[input.ptr]], [[plan.ptr]]]);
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
        values.forEach((value) => set.add(value));
        const plain = set.values();
        set.invert();
        const inverted = set.values();
        set.invert();
        assert.deepStrictEqual([plain, inverted, set.values()], [expected, undefined, expected]);
    }),
);

it.effect(
    'grows its memory for a face larger than that memory and keeps set values read before',
    Effect.fnUntraced(function* () {
        const subsetter = yield* instantiate;
        const set = (yield* owned(() => subsetter.createInput())).set(SubsetSets.UNICODE);
        set.add(0x42);
        set.add(0x41);
        const values = set.values();
        const held = subsetter.wasm.memory.buffer.byteLength;
        yield* owned(() => subsetter.createFace(new Uint8Array(held)));
        set.delete(0x41);
        set.add(0xe9);
        assert.deepStrictEqual([subsetter.wasm.memory.buffer.byteLength > held, values, set.values()], [true, Uint32Array.of(0x41, 0x42), Uint32Array.of(0x42, 0xe9)]);
    }),
);
