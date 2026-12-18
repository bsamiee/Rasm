import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Verse } from '@rasm/typography/composition/verse';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { type Array, Effect, Layer } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FONT = syntheticFont({
    glyphs: [
        { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
        { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
        { name: 'alef', unicode: 0x05_d0, advance: 500, right: 400, top: 600 },
    ],
});
const SETTINGS = [Verse.Setting.cases.Columns.make({ gap: 4 }), Verse.Setting.cases.Staggered.make({ indent: 4 })] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const verseOf = Effect.fnUntraced(function* (texts: Array.NonEmptyReadonlyArray<string>, measure: number, settings: Array.NonEmptyReadonlyArray<typeof Verse.Setting.Type>) {
    const face = yield* Face.open(Face.Source.make({ data: FONT }));
    const style = yield* ParagraphStyle.merge(ParagraphStyle.make({}), { spacing: { word: { max: 2 } } });
    const hemistichs = yield* Effect.forEach(texts, (text) => Paragraph.of(text, style, [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size: 8 }), font: FontStack.of([face]) })]));
    return Verse.of(hemistichs, measure, settings);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto), { excludeTestServices: true })('Verse', (methods) => {
    methods.effect.each([
        {
            measure: 40,
            setting: 'Columns',
            width: 12,
            placements: [
                { row: 0, indents: { start: 6, end: 22 } },
                { row: 0, indents: { start: 22, end: 6 } },
            ],
            advances: [12, 12],
        },
        {
            measure: 20,
            setting: 'Staggered',
            width: 12,
            placements: [
                { row: 0, indents: { start: 0, end: 8 } },
                { row: 1, indents: { start: 8, end: 0 } },
            ],
            advances: [12, 12],
        },
        {
            measure: 14,
            setting: 'Staggered squeezed below the widest hemistich',
            width: 14 - 4,
            placements: [
                { row: 0, indents: { start: 0, end: 4 } },
                { row: 1, indents: { start: 4, end: 0 } },
            ],
            advances: [12, 10],
        },
    ])(
        'sets hemistichs 12 and 10 px wide in $setting at measure $measure on a hemistich width of $width',
        Effect.fnUntraced(function* ({ measure, width, placements, advances }) {
            const verse = yield* verseOf(['AAA', 'A A'], measure, SETTINGS);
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
                (yield* verseOf(texts, 40, SETTINGS)).hemistichs.map(({ line }) => line.offset),
                offsets,
            );
        }),
    );

    methods.effect(
        'staggers three hemistichs to the start, center, and end sides one indent apart',
        Effect.fnUntraced(function* () {
            const verse = yield* verseOf(['AAA', 'A A', 'AAA'], 20, [Verse.Setting.cases.Staggered.make({ indent: 4, sides: ['start', 'center', 'end'] })]);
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
});
