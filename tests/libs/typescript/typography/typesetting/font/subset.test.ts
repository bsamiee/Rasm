import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { FontFace } from '@rasm/typesetting/font/face';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Array, Effect, flow, Option, Order, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const DIGITS_AV = [...Array.range(0x30, 0x39), 0x41, 0x56];
const decodePlan = Schema.decodeEffect(Schema.fromJsonString(FontFace.SubsetPlan));
const opened = (data: Uint8Array) => FontLoader.use(({ open }) => open(data));
const inter = opened(readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'))));
const subset = (plan: Parameters<FontLoader['Service']['subset']>[1]) => FontLoader.use((loader) => Effect.flatMap(inter, (face) => loader.subset(face, plan)));
const subsetted = flow(subset, Effect.flatMap(opened));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('FontLoader.subset', (methods) => {
    methods.effect.each([
        { unicodes: { _tag: 'Text', text: 'Hello' }, codePoints: [0x48, 0x65, 0x6c, 0x6f] },
        { unicodes: { _tag: 'Set', codePoints: [0x41, 0x56, 0x10_ff_fd] }, codePoints: [0x41, 0x56] },
        { unicodes: { _tag: 'Text', text: '' }, codePoints: [] },
    ] as const)(
        'maps exactly the code points of a $unicodes._tag plan that the face maps, here $codePoints',
        Effect.fnUntraced(function* ({ unicodes, codePoints }, testContext) {
            const face = yield* subsetted({ unicodes, container: 'sfnt' });

            testContext.expect(Array.sort(face.codePoints, Order.Number)).toStrictEqual(codePoints);
        }),
    );

    methods.effect.each([
        { container: 'woff2', signature: [0x77, 0x4f, 0x46, 0x32] },
        { container: 'sfnt', signature: [0x00, 0x01, 0x00, 0x00] },
    ] as const)(
        'writes a $container file under its signature that opens to the subset code points',
        Effect.fnUntraced(function* ({ container, signature }) {
            const bytes = yield* subset({ unicodes: { _tag: 'Set', codePoints: [0x41] }, container });
            assert.deepStrictEqual({ signature: [...bytes.subarray(0, 4)], codePoints: [...(yield* opened(bytes)).codePoints] }, { signature, codePoints: [0x41] });
        }),
    );

    methods.effect.each([
        { axes: { wght: { _tag: 'Pinned', value: 700 } }, instance: { axes: [], weight: 700 } },
        { axes: { wght: { _tag: 'Range', min: 300, default: 400, max: 600 } }, instance: { axes: [{ tag: 'wght', min: 300, default: 400, max: 600 }], weight: 400 } },
        { axes: { wght: { _tag: 'Range', max: 600 } }, instance: { axes: [{ tag: 'wght', min: 100, default: 400, max: 600 }], weight: 400 } },
    ] as const)(
        'instances the wght axis of Inter by a $axes.wght._tag plan as hb-subset --instance does',
        Effect.fnUntraced(function* ({ axes, instance }, testContext) {
            const face = yield* subsetted({ unicodes: { _tag: 'Set', codePoints: [0x41] }, axes, container: 'sfnt' });

            testContext.expect({ axes: face.axes.map(Struct.pick(['tag', 'min', 'default', 'max'])), weight: face.weight }).toStrictEqual(instance);
        }),
    );

    methods.effect(
        'refuses an axis the face lacks as Unsupported',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(subset({ unicodes: { _tag: 'All' }, axes: { ZZZZ: { _tag: 'Pinned', value: 100 } }, container: 'sfnt' }));
            assert.strictEqual(error._tag === 'TypesettingError' ? error.reason._tag : error._tag, 'Unsupported');
        }),
    );

    methods.effect(
        'cuts by a plan a file states in part, and refuses one whose axis tag has five letters',
        Effect.fnUntraced(function* () {
            const plan = (tag: string) => decodePlan(`{ "unicodes": { "_tag": "Text", "text": "AV" }, "axes": { "${tag}": { "_tag": "Pinned", "value": 700 } } }`);
            const face = yield* subsetted(yield* Schema.encodeEffect(FontFace.SubsetPlan)(yield* plan('wght')));
            assert.deepStrictEqual({ weight: face.weight, glyphs: face.glyphCount, codePoints: Array.sort(face.codePoints, Order.Number) }, { weight: 700, glyphs: 3, codePoints: [0x41, 0x56] });
            assert.isTrue(Schema.isSchemaError(yield* Effect.flip(plan('wghts'))));
        }),
    );

    methods.effect(
        'keeps source glyph ids under retain and numbers kept glyphs from 1 in source order under renumber',
        Effect.fnUntraced(function* () {
            const codePoints = [0x42, 0x41];
            const glyphs = (face: FontFace) => codePoints.map((codePoint) => Option.getOrThrow(face.glyph(codePoint)));
            const original = glyphs(yield* inter);
            const faces = yield* Effect.forEach(['retain', 'renumber'] as const, (glyphIds) => subsetted({ unicodes: { _tag: 'Set', codePoints }, glyphIds, container: 'sfnt' }));
            const sourceOrder = Array.sort(original, Order.Number);
            assert.deepStrictEqual(faces.map(glyphs), [original, original.map((glyph) => sourceOrder.indexOf(glyph) + 1)]);
        }),
    );

    methods.effect(
        'adds the glyph ids a plan names beside the glyphs of its text, mapping their code points',
        Effect.fnUntraced(function* () {
            const glyph = yield* Effect.fromOption((yield* inter).glyph(0x42));
            const faces = yield* Effect.forEach([[], [glyph]], (glyphs) => subsetted({ unicodes: { _tag: 'Text', text: 'A' }, glyphs, container: 'sfnt' }));
            assert.deepStrictEqual(
                faces.map((face) => ({ glyphs: face.glyphCount, codePoints: Array.sort(face.codePoints, Order.Number) })),
                [
                    { glyphs: 2, codePoints: [0x41] },
                    { glyphs: 3, codePoints: [0x41, 0x42] },
                ],
            );
        }),
    );

    methods.effect.each([
        { features: { _tag: 'Default', added: [] }, tags: ['dnom', 'frac', 'kern', 'numr'] },
        { features: { _tag: 'Default', added: ['tnum'] }, tags: ['dnom', 'frac', 'kern', 'numr', 'tnum'] },
        { features: { _tag: 'Retain' }, tags: ['dnom', 'frac', 'kern', 'numr', 'pnum', 'tnum'] },
        { features: { _tag: 'Only', tags: ['kern'] }, tags: ['kern'] },
    ] as const)(
        'keeps the layout features hb-subset keeps for digits, A, and V under a $features._tag plan',
        Effect.fnUntraced(function* ({ features, tags }, testContext) {
            const face = yield* subsetted({ unicodes: { _tag: 'Set', codePoints: DIGITS_AV }, features, container: 'sfnt' });

            testContext.expect(Array.sort(face.layout.tags, Order.String)).toStrictEqual(tags);
        }),
    );

    methods.effect.each([
        {
            codePoints: [0x30, 0x41, 0x42, 0x44, 0x30_01, 0x30_42, 0x30_fc, 0x4e_00],
            slices: [
                { script: 'Zyyy', unicodeRange: 'U+0030', codePoints: [0x30] },
                { script: 'Latn', unicodeRange: 'U+0041-0042, U+0044', codePoints: [0x41, 0x42, 0x44] },
                { script: 'Hira', unicodeRange: 'U+3001, U+3042, U+30FC', codePoints: [0x30_01, 0x30_42, 0x30_fc] },
                { script: 'Hani', unicodeRange: 'U+3001, U+4E00', codePoints: [0x30_01, 0x4e_00] },
            ],
        },
        { codePoints: [], slices: [] },
    ] as const)(
        'slices the code points $codePoints by Script_Extensions of the letters the face holds into CSS unicode-range lists',
        Effect.fnUntraced(function* ({ codePoints, slices }) {
            const face = yield* opened(sampleFont({ family: 'Scripts', glyphs: codePoints.map((unicode) => ({ name: `u${unicode.toString(16)}`, unicode, advance: 600, right: 500, top: 700 })) }));
            assert.sameDeepMembers<(typeof slices)[number] | ReturnType<typeof face.slices>[number]>(face.slices(), [...slices]);
        }),
    );
});
