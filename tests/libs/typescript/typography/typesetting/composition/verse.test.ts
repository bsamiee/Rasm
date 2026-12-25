import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { Verse } from '@rasm/typesetting/composition/verse';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { type Array, Effect, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const FONT = sampleFont({
    glyphs: [
        { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
        { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
        { name: 'alef', unicode: 0x05_d0, advance: 500, right: 400, top: 600 },
    ],
});
const LAYOUTS = [{ gap: 4 }, { indent: 4 }] as const;

const verseOf = Effect.fnUntraced(function* (texts: Array.NonEmptyReadonlyArray<string>, measure: number, layouts: (typeof Verse.Options)['Encoded']['layouts'] = LAYOUTS) {
    const face = yield* FontLoader.use((loader) => loader.open(FONT));
    const hemistichs = yield* Effect.forEach(texts, (text) => Paragraph.of(text, { families: [[face]], character: { size: 8 }, paragraph: { spacing: { word: { max: 2 } } } }));
    return Verse.of(hemistichs, { measure, layouts });
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('Verse', (methods) => {
    methods.effect.each([
        {
            measure: 40,
            layout: 'two columns',
            width: 12,
            placements: [
                { row: 0, indents: { start: 6, end: 22 } },
                { row: 0, indents: { start: 22, end: 6 } },
            ],
            advances: [12, 12],
        },
        {
            measure: 20,
            layout: 'staggered rows',
            width: 12,
            placements: [
                { row: 0, indents: { start: 0, end: 8 } },
                { row: 1, indents: { start: 8, end: 0 } },
            ],
            advances: [12, 12],
        },
        {
            measure: 14,
            layout: 'staggered rows squeezed below the widest hemistich',
            width: 14 - 4,
            placements: [
                { row: 0, indents: { start: 0, end: 4 } },
                { row: 1, indents: { start: 4, end: 0 } },
            ],
            advances: [12, 10],
        },
    ])(
        'sets hemistichs 12 and 10 px wide in $layout at measure $measure on a hemistich width of $width',
        Effect.fnUntraced(function* ({ measure, width, placements, advances }) {
            const verse = yield* verseOf(['AAA', 'A A'], measure);
            assert.deepStrictEqual({ width: verse.width, placements: verse.hemistichs.map(({ row, indents }) => ({ row, indents })), advances: verse.hemistichs.map(({ line }) => line.advance()) }, { width, placements, advances });
        }),
    );

    methods.effect.each([
        { direction: 'left-to-right', texts: ['AAA', 'A A'] as const, offsets: [6, 22] },
        { direction: 'right-to-left', texts: ['\u05D0\u05D0\u05D0', '\u05D0 \u05D0'] as const, offsets: [22, 6] },
        { direction: 'left-to-right with a right-to-left second hemistich', texts: ['AAA', '\u05D0 \u05D0'] as const, offsets: [6, 22] },
    ])(
        'puts the first hemistich of a $direction verse on its starting side',
        Effect.fnUntraced(function* ({ texts, offsets }) {
            assert.deepStrictEqual(
                (yield* verseOf(texts, 40)).hemistichs.map(({ line }) => line.offset),
                offsets,
            );
        }),
    );

    methods.effect(
        'staggers three hemistichs to the start, center, and end sides one indent apart',
        Effect.fnUntraced(function* () {
            const verse = yield* verseOf(['AAA', 'A A', 'AAA'], 20, [{ indent: 4, sides: ['start', 'center', 'end'] }]);
            assert.deepStrictEqual(
                verse.hemistichs.map(({ row, indents }) => ({ row, indents })),
                [
                    { row: 0, indents: { start: 0, end: 8 } },
                    { row: 1, indents: { start: 4, end: 4 } },
                    { row: 2, indents: { start: 8, end: 0 } },
                ],
            );
        }),
    );

    methods.effect(
        'stacks its rows by the highest ascent and descent of each and draws every hemistich at its baseline, y down',
        Effect.fnUntraced(function* () {
            const verse = yield* verseOf(['AAA', 'AAA', 'AAA', 'AAA'], 40);
            const { ascent, descent } = verse.hemistichs[0].line;
            assert.deepStrictEqual(
                verse.hemistichs.map(({ row, baseline }) => ({ row, baseline })),
                [0, 0, 1, 1].map((row) => ({ row, baseline: ascent + row * (ascent + descent) })),
            );
            const ink = Option.getOrThrow(verse.drawing.outline().bounds());
            assert.deepStrictEqual([ink.minY, ink.maxY], [ascent - 0.7 * 8, 2 * ascent + descent]);
        }),
    );
});
