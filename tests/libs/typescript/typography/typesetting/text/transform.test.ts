import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { Array, Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const FACE = FontLoader.use((loader) => loader.open(sampleFont()));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('text-transform', (methods) => {
    methods.effect.each([
        { text: 'i', change: { language: 'tr', transform: { case: 'uppercase' as const } }, transformed: '\u{130}', offsets: [0, 1] },
        { text: 'i', change: { language: 'en', transform: { case: 'uppercase' as const } }, transformed: 'I', offsets: [0, 1] },
        { text: 'I', change: { language: 'tr', transform: { case: 'lowercase' as const } }, transformed: '\u{131}', offsets: [0, 1] },
        { text: 'ßaß', change: { language: 'de', transform: { case: 'uppercase' as const } }, transformed: 'SSASS', offsets: [0, 2, 3, 5] },
        { text: 'ΟΔΟΣ', change: { language: 'el', transform: { case: 'lowercase' as const } }, transformed: 'οδο\u{3C2}', offsets: [0, 1, 2, 3, 4] },
        { text: 'ijssel', change: { language: 'nl', transform: { case: 'capitalize' as const } }, transformed: 'IJssel', offsets: [0, 1, 2, 3, 4, 5, 6] },
        { text: 'hello world', change: { language: 'en', transform: { case: 'capitalize' as const } }, transformed: 'Hello World', offsets: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] },
        { text: "o'neil", change: { language: 'en', transform: { case: 'capitalize' as const } }, transformed: "O'neil", offsets: [0, 1, 2, 3, 4, 5, 6] },
        { text: '3rd', change: { language: 'en', transform: { case: 'capitalize' as const } }, transformed: '3rd', offsets: [0, 1, 2, 3] },
        { text: '\u{1C6}ungla', change: { transform: { case: 'capitalize' as const } }, transformed: '\u{1C5}ungla', offsets: [0, 1, 2, 3, 4, 5, 6] },
        { text: 'e\u{301}te\u{301}', change: { language: 'fr', transform: { case: 'capitalize' as const } }, transformed: 'E\u{301}te\u{301}', offsets: [0, 1, 2, 3, 4, 5] },
        { text: 'x', change: { transform: { case: 'math-auto' as const } }, transformed: '\u{1D465}', offsets: [0, 2] },
        { text: 'h', change: { transform: { case: 'math-auto' as const } }, transformed: '\u{210E}', offsets: [0, 1] },
        { text: 'xy', change: { transform: { case: 'math-auto' as const } }, transformed: 'xy', offsets: [0, 1, 2] },
        { text: 'ab', change: { transform: { fullWidth: true } }, transformed: '\u{FF41}\u{FF42}', offsets: [0, 1, 2] },
        { text: 'a b', change: { transform: { fullWidth: true } }, transformed: '\u{FF41}\u{3000}\u{FF42}', offsets: [0, 1, 2, 3] },
        { text: '\u{FF71}', change: { transform: { fullWidth: true } }, transformed: '\u{30A2}', offsets: [0, 1] },
        { text: '\u{3041}\u{3043}', change: { transform: { fullSizeKana: true } }, transformed: '\u{3042}\u{3044}', offsets: [0, 1, 2] },
        { text: '\u{1B132}', change: { transform: { fullSizeKana: true } }, transformed: '\u{3053}', offsets: [0, 0, 1] },
    ])(
        'transforms $text into $transformed and maps each source offset onto the start of its image (CSS Text text-transform, MathML Core math-auto)',
        Effect.fnUntraced(function* ({ text, change, transformed, offsets }) {
            const paragraph = yield* Paragraph.of(text, { families: [[yield* FACE]], character: change });
            assert.deepStrictEqual({ text: paragraph.text, offsets: Array.makeBy(text.length + 1, paragraph.offset) }, { text: transformed, offsets });
        }),
    );

    methods.effect.each([
        { text: 'hello', cut: 3, first: 'capitalize', second: 'none', transformed: 'Hello' },
        { text: 'hello', cut: 3, first: 'none', second: 'capitalize', transformed: 'hello' },
        { text: 'abcd', cut: 2, first: 'uppercase', second: 'none', transformed: 'ABcd' },
    ] as const)(
        'transforms $text by $first before offset $cut and $second after it, a word taking the case of the run holding its first letter',
        Effect.fnUntraced(function* ({ text, cut, first, second, transformed }) {
            const piece = (part: string, form: typeof first | typeof second) => ({ _tag: 'Text' as const, text: part, character: { transform: { case: form } } });
            const paragraph = yield* Paragraph.of([piece(text.slice(0, cut), first), piece(text.slice(cut), second)], { families: [[yield* FACE]] });
            assert.strictEqual(paragraph.text, transformed);
        }),
    );
});
