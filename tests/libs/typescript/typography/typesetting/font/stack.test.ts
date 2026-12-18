import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Array, Effect, Layer, Option, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);
const CAPITALS = syntheticFont({
    family: 'Capitals',
    glyphs: [
        { name: 'zero', unicode: 0x30, advance: 500, right: 400, top: 700 },
        { name: 'A', unicode: 0x41, advance: 600, right: 500, top: 700 },
        { name: 'B', unicode: 0x42, advance: 600, right: 500, top: 700 },
    ],
});
const MINUSCULES = syntheticFont({
    family: 'Minuscules',
    glyphs: [
        { name: 'zero', unicode: 0x30, advance: 625, right: 500, top: 700 },
        { name: 'x', unicode: 0x78, advance: 500, right: 400, top: 500 },
        { name: 'y', unicode: 0x79, advance: 500, right: 400, top: 500 },
        { name: 'z', unicode: 0x7a, advance: 500, right: 400, top: 500 },
    ],
});
const PICTOGRAPHS = [
    { name: 'heart', unicode: 0x27_64, advance: 800, right: 700, top: 700 },
    { name: 'grinning', unicode: 0x1_f6_00, advance: 900, right: 800, top: 800 },
];
const OUTLINED = syntheticFont({ family: 'Outlined', glyphs: PICTOGRAPHS });
const COLORED = syntheticFont({
    family: 'Colored',
    glyphs: PICTOGRAPHS,
    palettes: [['#ff0000']],
    layers: new Map([
        [1, [{ glyph: 1, paletteIndex: 0 }]],
        [2, [{ glyph: 2, paletteIndex: 0 }]],
    ]),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = (data: Uint8Array) => Face.open(Face.Source.make({ data }));
const styled = ({ weight = 400, width = 5, italic = 0 }: { readonly weight?: number; readonly width?: number; readonly italic?: number }) =>
    syntheticFont(
        {},
        {
            tables: {
                'OS/2': Array.makeBy(
                    39,
                    (word) =>
                        new Map([
                            [2, weight],
                            [3, width],
                            [31, italic],
                        ]).get(word) ?? 0,
                ),
            },
        },
    );
const matched = Effect.fnUntraced(function* (faces: Array.NonEmptyReadonlyArray<Parameters<typeof styled>[0]>, request: Parameters<typeof CharacterStyle.make>[0]) {
    const [{ face, synthesis }] = FontStack.of(yield* Effect.forEach(faces, (style) => opened(styled(style)))).match(CharacterStyle.make(request));
    return { face: Struct.pick(face, ['weight', 'width', 'italic']), synthesis };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('FontStack', (methods) => {
    methods.effect.each([
        { request: { weight: 400 }, faces: [{ weight: 300 }, { weight: 500 }, { weight: 700 }], weight: 500 },
        { request: { weight: 450 }, faces: [{ weight: 300 }, { weight: 600 }], weight: 300 },
        { request: { weight: 350 }, faces: [{ weight: 200 }, { weight: 500 }], weight: 200 },
        { request: { weight: 550 }, faces: [{ weight: 500 }, { weight: 700 }], weight: 700 },
    ] as const)(
        'answers font-weight $request.weight with the $weight face in CSS Fonts 4 font-weight search order',
        Effect.fnUntraced(function* ({ request, faces, weight }) {
            assert.deepStrictEqual(yield* matched(faces, request), { face: { weight, width: 100, italic: 0 }, synthesis: { bold: false, slant: Option.none() } });
        }),
    );

    methods.effect.each([
        { request: { width: 100 }, faces: [{ width: 4 }, { width: 7 }], face: { weight: 400, width: 87.5, italic: 0 } },
        { request: { width: 112.5 }, faces: [{ width: 4 }, { width: 7 }], face: { weight: 400, width: 125, italic: 0 } },
        { request: { width: 87.5 }, faces: [{ width: 5 }, { width: 6 }], face: { weight: 400, width: 100, italic: 0 } },
        {
            request: { width: 100, weight: 400 },
            faces: [
                { width: 5, weight: 900 },
                { width: 7, weight: 400 },
            ],
            face: { weight: 900, width: 100, italic: 0 },
        },
    ] as const)(
        'answers font-stretch $request.width with the $face.width face before weighing font-weight',
        Effect.fnUntraced(function* ({ request, faces, face }) {
            assert.deepStrictEqual(yield* matched(faces, request), { face, synthesis: { bold: false, slant: Option.none() } });
        }),
    );

    methods.effect.each([
        { slope: CharacterStyle.fields.slope.schema.cases.Italic.make({}), style: 'auto', weight: 400, faces: [{}, { italic: 1 }], italic: 1, synthesis: { bold: false, slant: Option.none() } },
        { slope: CharacterStyle.fields.slope.schema.cases.Italic.make({}), style: 'auto', weight: 400, faces: [{}], italic: 0, synthesis: { bold: false, slant: Option.some(14) } },
        { slope: CharacterStyle.fields.slope.schema.cases.Normal.make({}), style: 'auto', weight: 400, faces: [{ italic: 1 }, {}], italic: 0, synthesis: { bold: false, slant: Option.none() } },
        { slope: CharacterStyle.fields.slope.schema.cases.Italic.make({}), style: 'oblique-only', weight: 400, faces: [{}], italic: 0, synthesis: { bold: false, slant: Option.none() } },
        { slope: CharacterStyle.fields.slope.schema.cases.Oblique.make({ angle: 20 }), style: 'oblique-only', weight: 400, faces: [{}], italic: 0, synthesis: { bold: false, slant: Option.some(20) } },
        { slope: CharacterStyle.fields.slope.schema.cases.Oblique.make({ angle: 20 }), style: 'none', weight: 400, faces: [{}], italic: 0, synthesis: { bold: false, slant: Option.none() } },
        { slope: CharacterStyle.fields.slope.schema.cases.Italic.make({}), style: 'auto', weight: 700, faces: [{ italic: 1 }, { weight: 700 }], italic: 1, synthesis: { bold: true, slant: Option.none() } },
    ] as const)(
        'answers font-style $slope._tag with italic $italic under font-synthesis-style $style, narrowing style before weight $weight',
        Effect.fnUntraced(function* ({ slope, style, weight, faces, italic, synthesis }) {
            assert.deepStrictEqual(yield* matched(faces, { slope, weight, synthesis: CharacterStyle.fields.synthesis.schema.make({ style }) }), { face: { weight: 400, width: 100, italic }, synthesis });
        }),
    );

    methods.effect.each([
        { weight: 600, allowed: 'auto', face: 400, bold: true },
        { weight: 599, allowed: 'auto', face: 400, bold: false },
        { weight: 700, allowed: 'auto', face: 600, bold: false },
        { weight: 700, allowed: 'none', face: 400, bold: false },
    ] as const)(
        'synthesizes bold for weight $weight over a $face face only from 600 up to a lighter face under font-synthesis-weight $allowed',
        Effect.fnUntraced(function* ({ weight, allowed, face, bold }) {
            assert.deepStrictEqual(yield* matched([{ weight: face }], { weight, synthesis: CharacterStyle.fields.synthesis.schema.make({ weight: allowed }) }), { face: { weight: face, width: 100, italic: 0 }, synthesis: { bold, slant: Option.none() } });
        }),
    );

    methods.effect.each([
        {
            text: 'ABxyAz',
            runs: [
                { start: 0, end: 2, family: 'Capitals' },
                { start: 2, end: 4, family: 'Minuscules' },
                { start: 4, end: 5, family: 'Capitals' },
                { start: 5, end: 6, family: 'Minuscules' },
            ],
        },
        {
            text: 'AQx',
            runs: [
                { start: 0, end: 2, family: 'Capitals' },
                { start: 2, end: 3, family: 'Minuscules' },
            ],
        },
        {
            text: 'x\u{10FFFD}',
            runs: [
                { start: 0, end: 1, family: 'Minuscules' },
                { start: 1, end: 3, family: 'Capitals' },
            ],
        },
        { text: '', runs: [{ start: 0, end: 0, family: 'Capitals' }] },
    ] as const)(
        'splits "$text" into runs of the first family covering each grapheme, uncovered ones joining the first family',
        Effect.fnUntraced(function* ({ text, runs }) {
            const stack = FontStack.of([yield* opened(CAPITALS)], [yield* opened(MINUSCULES)]);
            assert.deepStrictEqual(
                stack.runs(text, CharacterStyle.make({})).map(({ span, face, scale }) => ({ start: span.start, end: span.end, family: face.family, scale })),
                runs.map((run) => ({ ...run, family: Option.some(run.family), scale: 1 })),
            );
        }),
    );

    methods.effect.prop(
        'tiles any text with runs from offset 0 to its length, adjacent runs taking different faces',
        { text: Schema.String },
        Effect.fnUntraced(function* ({ text }) {
            const runs = FontStack.of([yield* opened(CAPITALS)], [yield* opened(MINUSCULES)]).runs(text, CharacterStyle.make({}));
            const ends = runs.map(({ span }) => span.end);
            assert.deepStrictEqual({ starts: runs.map(({ span }) => span.start), end: ends.at(-1), changes: runs.slice(1).map(({ face }, index) => face !== runs[index]?.face) }, { starts: [0, ...ends.slice(0, -1)], end: text.length, changes: runs.slice(1).map(() => true) });
        }),
    );

    methods.effect.each([
        { sizeAdjust: Option.none(), scales: [1, 1] },
        { sizeAdjust: Option.some<Option.Option.Value<CharacterStyle['sizeAdjust']>>({ metric: 'ch-width', value: { _tag: 'FromFont' } }), scales: [500 / 500, 500 / 625] },
        { sizeAdjust: Option.some<Option.Option.Value<CharacterStyle['sizeAdjust']>>({ metric: 'ch-width', value: { _tag: 'Number', ratio: 1 } }), scales: [1000 / 500, 1000 / 625] },
    ] as const)(
        'scales the runs of "0x" to $scales by the font-size-adjust aspect over each face ch-width, from-font reading the first face',
        Effect.fnUntraced(function* ({ sizeAdjust, scales }, testContext) {
            const stack = FontStack.of([yield* opened(CAPITALS)], [yield* opened(MINUSCULES)]);

            testContext.expect(stack.runs('0x', CharacterStyle.make({ sizeAdjust })).map(Struct.get('scale'))).toStrictEqual(scales);
        }),
    );

    methods.effect.each([
        { text: '', missing: [] },
        { text: 'ABxy', missing: [] },
        { text: 'AQxQ\u{10FFFD}', missing: ['Q', '\u{10FFFD}'] },
    ] as const)(
        'reports each code point of "$text" no family covers once',
        Effect.fnUntraced(function* ({ text, missing }, testContext) {
            const stack = FontStack.of([yield* opened(CAPITALS)], [yield* opened(MINUSCULES)]);

            testContext.expect(stack.missing(text, CharacterStyle.make({}))).toStrictEqual(missing);
        }),
    );

    methods.effect.each([
        { text: '\u{2764}', emoji: 'normal', family: 'Outlined' },
        { text: '\u{2764}', emoji: 'emoji', family: 'Colored' },
        { text: '\u{2764}', emoji: 'unicode', family: 'Outlined' },
        { text: '\u{1F600}', emoji: 'normal', family: 'Colored' },
        { text: '\u{1F600}', emoji: 'unicode', family: 'Colored' },
        { text: '\u{1F600}', emoji: 'text', family: 'Outlined' },
    ] as const)(
        'takes $text under font-variant-emoji $emoji from the $family face by its Emoji_Presentation',
        Effect.fnUntraced(function* ({ text, emoji, family }) {
            const stack = FontStack.of([yield* opened(OUTLINED)], [yield* opened(COLORED)]);
            assert.deepStrictEqual(
                stack.runs(text, CharacterStyle.make({ emoji })).map(({ face }) => face.family),
                [Option.some(family)],
            );
        }),
    );
});
