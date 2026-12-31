import { assert } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { decoration } from '@rasm/typesetting/composition/decoration';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { Array, Effect } from 'effect';
import { fonts } from '#/fonts';

// --- [FIXTURES] ------------------------------------------------------------------------

const GLYPHS = [
    { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
    { name: 'p', unicode: 0x70, advance: 500, left: 125, bottom: -375, right: 375, top: 500 },
    { name: 'uni4E00', unicode: 0x4e_00, advance: 1000, left: 375, bottom: -375, right: 625, top: 750 },
    { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
    { name: 'comma', unicode: 0x2c, advance: 250, bottom: -125, right: 125, top: 125 },
    { name: 'numbersign', unicode: 0x23, advance: 500, right: 400, top: 700 },
    { name: 'bullet', unicode: 0x20_22, advance: 500, left: 125, bottom: 250, right: 375, top: 500 },
];

const FONT = sampleFont({
    glyphs: GLYPHS,
    tables: { hhea: [1, 0, 750, -250, 0, 1000, 0, 0, 1000, 1, new Uint8Array(14), GLYPHS.length + 1], 'OS/2': [0, 0, 400, 5, 0, new Uint8Array(16), 125, 375, new Uint8Array(28), 'NONE', 0x40, 0x20, 0x4e_00, 750, -250, 0, 750, 250], post: [3, 0, 0, 0, -125, 125, new Uint8Array(20)] },
});

const lineOf = Effect.fnUntraced(function* (runs: Array.NonEmptyReadonlyArray<readonly [text: string, size: number]>) {
    const face = yield* fonts.open(FONT);
    const content = Array.map(runs, ([text, size]) => ({ _tag: 'Text' as const, text, character: { size } }));
    const paragraph = yield* Paragraph.of(content, { families: [[face]] });
    return paragraph.compose(100)[0];
});

const mixed = lineOf([
    ['A', 8],
    ['A', 24],
]);

const strike = { _tag: 'LineThrough', offset: 0 } as const;
const underline = { _tag: 'Underline', position: 'from-font', offset: 0 } as const;

// --- [TESTS] ---------------------------------------------------------------------------

fonts.suite('decoration', (methods) => {
    methods.effect.each([
        { text: 'ApA', kind: underline, skipInk: 'none', position: -1.5, spans: [[0, 12]] },
        {
            text: 'ApA',
            kind: underline,
            skipInk: 'auto',
            position: -1.5,
            spans: [
                [0, 4],
                [8, 12],
            ],
        },
        { text: 'ApA', kind: strike, skipInk: 'all', position: 2.5, spans: [[0, 12]] },
        { text: '\u4E00', kind: underline, skipInk: 'auto', position: -1.5, spans: [[0, 8]] },
        {
            text: '\u4E00',
            kind: underline,
            skipInk: 'all',
            position: -1.5,
            spans: [
                [0, 2],
                [6, 8],
            ],
        },
    ] as const)(
        'draws the $kind._tag of $text with text-decoration-skip-ink $skipInk, leaving one thickness of gap on each side of crossed ink',
        Effect.fnUntraced(function* ({ text, kind, skipInk, position, spans }) {
            const line = yield* lineOf([[text, 8]]);
            assert.deepStrictEqual(
                decoration(line, { kind, skipInk }),
                spans.map(([start, end]) => ({ start, end, position, thickness: 1 })),
            );
        }),
    );

    methods.effect.each([
        { name: 'from-font underline', options: { kind: underline }, position: -3.75, thickness: 2.5 },
        { name: 'from-font underline with text-underline-offset 2', options: { kind: { ...underline, offset: 2 } }, position: -5.75, thickness: 2.5 },
        { name: 'from-font underline with text-decoration-thickness 2', options: { kind: underline, thickness: 2 }, position: -3.5, thickness: 2 },
        { name: 'alphabetic underline', options: { kind: { ...underline, position: 'alphabetic' as const } }, position: -1.25, thickness: 2.5 },
        { name: 'under underline', options: { kind: { ...underline, position: 'under' as const } }, position: -7.25, thickness: 2.5 },
        { name: 'overline', options: { kind: { _tag: 'Overline' as const, offset: 0 } }, position: 19.25, thickness: 2.5 },
    ])(
        'draws one $name at $position across runs of 8 and 24 px weighted by their advances',
        Effect.fnUntraced(function* ({ options, position, thickness }) {
            assert.deepStrictEqual(decoration(yield* mixed, { ...options, skipInk: 'none' }), [
                { start: 0, end: 4, position, thickness },
                { start: 4, end: 16, position, thickness },
            ]);
        }),
    );

    methods.effect(
        'strikes each font size through its own OS/2 strikeout across runs of 8 and 24 px',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(decoration(yield* mixed, { kind: strike, skipInk: 'none' }), [
                { start: 0, end: 4, position: ((375 - 125 / 2) / 1000) * 8, thickness: (125 / 1000) * 8 },
                { start: 4, end: 16, position: ((375 - 125 / 2) / 1000) * 24, thickness: (125 / 1000) * 24 },
            ]);
        }),
    );

    methods.effect.each([
        { text: 'A, p#', position: 'over' as const, xs: [2, 10, 14], y: ((750 + 250 / 2) / 1000) * 8 },
        { text: 'A, p#', position: 'under' as const, xs: [2, 10, 14], y: ((-250 - 750 / 2) / 1000) * 8 },
        { text: ', ,', position: 'over' as const, xs: [], y: 0 },
    ])(
        'centers a half-size text-emphasis mark $position each grapheme of "$text" except separators and punctuation other than symbols',
        Effect.fnUntraced(function* ({ text, position, xs, y }) {
            const line = yield* lineOf([[text, 8]]);
            assert.deepStrictEqual(
                line.emphasize('\u2022', position).map(({ x, mark }) => ({ x, size: mark.size, offsets: mark.glyphs.map(({ xOffset, yOffset }) => [xOffset, yOffset]) })),
                xs.map((x) => ({ x, size: 4, offsets: [[((-500 / 1000) * 4) / 2, y]] })),
            );
        }),
    );
});
