import { readFileSync } from 'node:fs';
import { assert, it, vi } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Effect } from 'effect';
import { Blob, Face, Font } from 'harfbuzzjs';
import { SubsetSets } from 'harfbuzzjs/constants';
import source subsetModule from 'harfbuzzjs/dist/harfbuzz-subset.wasm';
import { SubsetFace, SubsetInput, SubsetPlan, SubsetSet, Subsetter } from 'harfbuzzjs/subset';
import { woff2Decode } from 'woff-lib/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));

const GLYPHS = [
    { name: 'A', unicode: 0x41, advance: 600, right: 500, top: 700 },
    { name: 'V', unicode: 0x56, advance: 600, right: 500, top: 700 },
];
const PROBE = syntheticFont({ family: 'HarfBuzzProbe', glyphs: GLYPHS });

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFace = (sfnt: Uint8Array) => {
    const blob = new Blob(sfnt);
    const face = new Face(blob, 0);
    return { blob, face, font: new Font(face) };
};

const acquireSubset = <A extends { readonly destroy: () => void }>(create: () => A | undefined) => Effect.acquireRelease(Effect.sync(create).pipe(Effect.flatMap(Effect.fromNullishOr)), (held) => Effect.sync(held.destroy));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'produces exact old/new/unicode SubsetPlan bijections',
    Effect.fnUntraced(function* () {
        const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
        const interSfnt = yield* Effect.promise(() => woff2Decode(INTER_WOFF2));
        const original = openFace(interSfnt);
        const face = yield* acquireSubset(() => subsetter.createFace(interSfnt));
        const input = yield* acquireSubset(() => subsetter.createInput());
        const wanted = [0x41, 0x42, 0x43];
        wanted.forEach((cp) => {
            input.set(SubsetSets.UNICODE).add(cp);
        });
        const plan = yield* acquireSubset(() => subsetter.createPlan(face, input));
        const oldToNew = plan.oldToNewGlyphMapping();
        const newToOld = plan.newToOldGlyphMapping();
        const unicodeToOld = plan.unicodeToOldGlyphMapping();
        assert.strictEqual(oldToNew.size, newToOld.size);
        oldToNew.forEach((newGid, oldGid) => {
            assert.strictEqual(newToOld.get(newGid), oldGid);
        });
        wanted.forEach((cp) => {
            assert.strictEqual(unicodeToOld.get(cp), original.font.nominalGlyph(cp));
        });
        const subsetBytes = plan.execute();
        assert.isDefined(subsetBytes);
        const sub = openFace(subsetBytes);
        assert.deepStrictEqual([...sub.face.collectUnicodes()], wanted);
        wanted.forEach((cp) => {
            const originalGlyph = original.font.nominalGlyph(cp);
            const subsetGlyph = sub.font.nominalGlyph(cp);
            assert.isDefined(originalGlyph);
            assert.isDefined(subsetGlyph);
            assert.strictEqual(oldToNew.get(originalGlyph), subsetGlyph);
            assert.strictEqual(newToOld.get(subsetGlyph), originalGlyph);
        });
    }),
);

it.effect(
    'retains COLR and CPAL tables when subsetting a colored glyph',
    Effect.fnUntraced(function* () {
        const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
        const sfnt = syntheticFont({
            family: 'HarfBuzzProbe',
            glyphs: GLYPHS,
            palettes: [['#cc2233', '#114488']],
            layers: new Map([
                [
                    1,
                    [
                        { glyph: 1, paletteIndex: 0 },
                        { glyph: 2, paletteIndex: 1 },
                    ],
                ],
            ]),
        });
        const colorFace = yield* acquireSubset(() => subsetter.createFace(sfnt));
        const colorInput = yield* acquireSubset(() => subsetter.createInput());
        colorInput.set(SubsetSets.UNICODE).add(0x41);
        const colorSubset = subsetter.subset(colorFace, colorInput);
        assert.isDefined(colorSubset);
        const openedColor = openFace(colorSubset);
        assert.isTrue(openedColor.face.hasColorLayers());
        assert.includeMembers(openedColor.face.tableTags(), ['COLR', 'CPAL']);
    }),
);

it.effect(
    'makes SubsetFace, SubsetInput, and SubsetPlan destroy idempotent without double-freeing WASM pointers',
    Effect.fnUntraced(function* () {
        const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
        const countedWasm = {
            ...subsetter.wasm,
            hb_face_destroy: vi.fn<typeof subsetter.wasm.hb_face_destroy>(subsetter.wasm.hb_face_destroy),
            free: vi.fn<typeof subsetter.wasm.free>(subsetter.wasm.free),
            hb_subset_input_destroy: vi.fn<typeof subsetter.wasm.hb_subset_input_destroy>(subsetter.wasm.hb_subset_input_destroy),
            hb_subset_plan_destroy: vi.fn<typeof subsetter.wasm.hb_subset_plan_destroy>(subsetter.wasm.hb_subset_plan_destroy),
        };
        const face = yield* acquireSubset(() => new SubsetFace(countedWasm, PROBE, 0));
        const input = yield* acquireSubset(() => new SubsetInput(countedWasm, countedWasm.hb_subset_input_create_or_fail()));
        input.set(SubsetSets.UNICODE).add(0x41);
        const plan = yield* acquireSubset(() => new SubsetPlan(countedWasm, countedWasm.hb_subset_plan_create_or_fail(face.ptr, input.ptr)));

        plan.destroy();
        plan.destroy();
        input.destroy();
        input.destroy();
        face.destroy();
        face.destroy();

        assert.deepStrictEqual(countedWasm.hb_face_destroy.mock.calls, [[face.ptr]]);
        assert.deepStrictEqual(countedWasm.hb_subset_input_destroy.mock.calls, [[input.ptr]]);
        assert.deepStrictEqual(countedWasm.hb_subset_plan_destroy.mock.calls, [[plan.ptr]]);
        assert.lengthOf(countedWasm.free.mock.calls, 1);
    }),
);

it.effect(
    'does not allocate while reading inverted SubsetSets, with or without exceptions',
    Effect.fnUntraced(function* () {
        const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
        const input = yield* acquireSubset(() => subsetter.createInput());
        const unicodes = input.set(SubsetSets.UNICODE);
        assert.deepStrictEqual(unicodes.values(), new Uint32Array([]));
        unicodes.add(0x42);
        unicodes.add(0x41);
        assert.deepStrictEqual(unicodes.values(), new Uint32Array([0x41, 0x42]));
        const allocate = vi.fn<typeof unicodes.wasm.malloc>(() => 0);
        const read = new SubsetSet({ ...unicodes.wasm, malloc: allocate }, unicodes.ptr);
        unicodes.invert();
        assert.isUndefined(read.values());
        assert.deepStrictEqual(allocate.mock.calls, []);
        unicodes.invert();
        assert.deepStrictEqual(unicodes.values(), new Uint32Array([0x41, 0x42]));
        unicodes.clear();
        unicodes.invert();
        assert.isUndefined(read.values());
        assert.deepStrictEqual(allocate.mock.calls, []);
    }),
);
