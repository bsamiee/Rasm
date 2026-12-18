import { assert, describe, it } from '@effect/vitest';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Option, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const line = (...words: Array.NonEmptyReadonlyArray<string>) => Recognition.Line.make({ confidence: 1, words: Array.map(words, (text) => Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(Box.make({ x: 0, y: 0, width: 20, height: 10 })) })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('recognized text', () => {
    it.for([
        { text: 'abc', slots: ['a', 'b', 'c'] },
        { text: 'שלום', slots: ['ם', 'ו', 'ל', 'ש'] },
        { text: 'A\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}B', slots: ['A', '\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}', 'B'] },
        { text: 'אב 12', slots: ['1', '2', ' ', 'ב', 'א'] },
    ])('places the graphemes of $text from left to right', ({ text, slots }) => {
        const graphemes = Recognition.graphemes(text);
        assert.strictEqual(graphemes.map((grapheme) => grapheme.text).join(''), text);
        assert.deepStrictEqual(
            graphemes.toSorted((left, right) => left.slot - right.slot).map((grapheme) => grapheme.text),
            slots,
        );
    });

    it.prop('gives every grapheme of any text a slot of its own', { text: Schema.String.check(Schema.isMaxLength(48)) }, ({ text }) => {
        const graphemes = Recognition.graphemes(text);
        assert.strictEqual(graphemes.map((grapheme) => grapheme.text).join(''), text);
        assert.sameMembers(
            graphemes.map(({ slot }) => slot),
            [...graphemes.keys()],
        );
    });

    it('reads blocks, list items, and table cells in order', () => {
        const cell = { column: 0, rowSpan: 1, columnSpan: 1, header: false, bounds: Box.make({ x: 0, y: 0, width: 100, height: 20 }) };
        const recognition = Recognition.make({
            width: 400,
            height: 600,
            rotation: 0,
            blocks: [
                Recognition.Block.cases.Paragraph.make({ lines: [line('Intro', 'text'), line('goes', 'on')] }),
                Recognition.Block.cases.List.make({ items: [[line('First')], [line('Second', 'item')]] }),
                Recognition.Block.cases.Table.make({ cells: [Recognition.Cell.make({ ...cell, row: 0, lines: [line('Head')] }), Recognition.Cell.make({ ...cell, row: 1, lines: [line('Cell', '42')] })] }),
                Recognition.Block.cases.Formula.make({ latex: Option.some('x^2'), lines: [line('x2')] }),
            ],
        });
        assert.strictEqual(recognition.text(), 'Intro text\ngoes on\n\nFirst\n\nSecond item\n\nHead\n\nCell 42\n\nx2\n\n');
    });
});
