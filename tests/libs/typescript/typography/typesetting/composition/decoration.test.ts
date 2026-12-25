import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { decoration } from '@rasm/typesetting/composition/decoration';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { Array, Effect } from 'effect';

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
    const face = yield* FontLoader.use((loader) => loader.open(FONT));
    const content = Array.map(runs, ([text, size]) => ({ _tag: 'Text' as const, text, character: { size } }));
    const paragraph = yield* Paragraph.of(content, { families: [[face]] });
    const [line] = paragraph.compose(100);
    return { paragraph, line };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('decoration', (methods) => {
    methods.effect.each([
        { text: 'ApA', name: 'underline', kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 0 }, skipInk: 'none' as const, segments: [{ start: 0, end: 12, position: -1.5, thickness: 1 }] },
        {
            text: 'ApA',
            name: 'underline',
            kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 0 },
            skipInk: 'auto' as const,
            segments: [
                { start: 0, end: 4, position: -1.5, thickness: 1 },
                { start: 8, end: 12, position: -1.5, thickness: 1 },
            ],
        },
        { text: 'ApA', name: 'line-through', kind: { _tag: 'LineThrough' as const, offset: 0 }, skipInk: 'all' as const, segments: [{ start: 0, end: 12, position: 2.5, thickness: 1 }] },
        { text: '\u4E00', name: 'underline', kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 0 }, skipInk: 'auto' as const, segments: [{ start: 0, end: 8, position: -1.5, thickness: 1 }] },
        {
            text: '\u4E00',
            name: 'underline',
            kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 0 },
            skipInk: 'all' as const,
            segments: [
                { start: 0, end: 2, position: -1.5, thickness: 1 },
                { start: 6, end: 8, position: -1.5, thickness: 1 },
            ],
        },
    ])(
        'draws the $name of $text with text-decoration-skip-ink $skipInk, leaving one thickness of gap on each side of crossed ink',
        Effect.fnUntraced(function* ({ text, kind, skipInk, segments }) {
            const { line } = yield* lineOf([[text, 8]]);
            assert.deepStrictEqual(decoration(line, { kind, skipInk }), segments);
        }),
    );

    methods.effect.each([
        { name: 'from-font underline', kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 0 }, statedThickness: undefined, position: -3.75, thickness: 2.5 },
        { name: 'from-font underline with text-underline-offset 2', kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 2 }, statedThickness: undefined, position: -5.75, thickness: 2.5 },
        { name: 'from-font underline with text-decoration-thickness 2', kind: { _tag: 'Underline' as const, position: 'from-font' as const, offset: 0 }, statedThickness: 2, position: -3.5, thickness: 2 },
        { name: 'alphabetic underline', kind: { _tag: 'Underline' as const, position: 'alphabetic' as const, offset: 0 }, statedThickness: undefined, position: -1.25, thickness: 2.5 },
        { name: 'under underline', kind: { _tag: 'Underline' as const, position: 'under' as const, offset: 0 }, statedThickness: undefined, position: -7.25, thickness: 2.5 },
        { name: 'overline', kind: { _tag: 'Overline' as const, offset: 0 }, statedThickness: undefined, position: 19.25, thickness: 2.5 },
    ])(
        'draws one $name at $position across runs of 8 and 24 px weighted by their advances',
        Effect.fnUntraced(function* ({ kind, statedThickness, position, thickness }) {
            const { line } = yield* lineOf([
                ['A', 8],
                ['A', 24],
            ]);
            assert.deepStrictEqual(decoration(line, { kind, ...(statedThickness !== undefined && { thickness: statedThickness }), skipInk: 'none' }), [
                { start: 0, end: 4, position, thickness },
                { start: 4, end: 16, position, thickness },
            ]);
        }),
    );

    methods.effect(
        'strikes each font size through its own OS/2 strikeout across runs of 8 and 24 px',
        Effect.fnUntraced(function* () {
            const { line } = yield* lineOf([
                ['A', 8],
                ['A', 24],
            ]);
            assert.deepStrictEqual(decoration(line, { kind: { _tag: 'LineThrough' as const, offset: 0 }, skipInk: 'none' }), [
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
            const { line } = yield* lineOf([[text, 8]]);
            assert.deepStrictEqual(
                line.emphasize('\u2022', position).map(({ x, mark }) => ({ x, size: mark.size, offsets: mark.glyphs.map(({ xOffset, yOffset }) => [xOffset, yOffset]) })),
                xs.map((x) => ({ x, size: 4, offsets: [[((-500 / 1000) * 4) / 2, y]] })),
            );
        }),
    );
});
