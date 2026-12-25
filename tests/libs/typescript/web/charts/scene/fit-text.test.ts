import { assert, it } from '@effect/vitest';
import { fitText } from '@rasm/web-charts/scene/fit-text';
import { Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'says by an ellipsis that a text goes on, and keeps each line within its width',
    { words: Schema.Array(Schema.Literals(['A', '01', 'und', 'Süd', 'Nord,', 'E-Mail', 'Veranstaltungen'])).check(Schema.isMinLength(1), Schema.isMaxLength(6)), width: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 30 })), lines: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 4 })) },
    ({ words, width, lines }) => {
        const letters = (text: string) => text.replaceAll(/[\s…]/gv, '');
        const { text, whole } = fitText(words.join(' '), { width, lines, measure: ({ length }) => length });
        const rows = text.split('\n');

        assert.isAtMost(rows.length, lines);
        rows.forEach((row) => assert.isAtMost(row.length, width));
        assert.isTrue(letters(words.join('')).startsWith(letters(text)));
        assert.strictEqual(whole, letters(text) === words.join(''));
        assert.strictEqual(text.endsWith('…'), !whole && text !== '');
    },
);

// --- [LINES]

it.each([
    { language: 'words into even lines', text: 'Nord Süd Ost West', width: 12, expected: 'Nord Süd\nOst West' },
    { language: 'a soft hyphen', text: 'Vertriebs\u{AD}gesellschaft', width: 14, expected: 'Vertriebs-\ngesellschaft' },
    { language: 'a number with a no-break space', text: 'über 10\u{A0}000 km', width: 9, expected: 'über\n10\u{A0}000 km' },
    { language: 'Thai, which writes no spaces', text: 'อัตราการเติบโต', width: 9, expected: 'อัตราการ\nเติบโต' },
])('breaks $language where a reader expects it', ({ text, width, expected }) => {
    assert.strictEqual(fitText(text, { width, lines: 3, measure: (line) => line.replaceAll(/\p{M}/gv, '').length }).text, expected);
});
