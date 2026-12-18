import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Array, Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Layer.provideMerge(Face.layer(1), Digest.layerWebCrypto), { excludeTestServices: true })('text-transform', (methods) => {
    methods.effect.each([
        { text: 'i', change: { language: Option.some('tr'), transform: { case: 'uppercase' as const } }, transformed: '\u{130}', offsets: [0, 1] },
        { text: 'i', change: { language: Option.some('en'), transform: { case: 'uppercase' as const } }, transformed: 'I', offsets: [0, 1] },
        { text: 'I', change: { language: Option.some('tr'), transform: { case: 'lowercase' as const } }, transformed: '\u{131}', offsets: [0, 1] },
        { text: 'straße', change: { language: Option.some('de'), transform: { case: 'uppercase' as const } }, transformed: 'STRASSE', offsets: [0, 1, 2, 3, 4, 6, 7] },
        { text: 'ΟΔΟΣ', change: { language: Option.some('el'), transform: { case: 'lowercase' as const } }, transformed: 'οδο\u{3C2}', offsets: [0, 1, 2, 3, 4] },
        { text: 'ijssel', change: { language: Option.some('nl'), transform: { case: 'capitalize' as const } }, transformed: 'IJssel', offsets: [0, 1, 2, 3, 4, 5, 6] },
        { text: 'hello world', change: { language: Option.some('en'), transform: { case: 'capitalize' as const } }, transformed: 'Hello World', offsets: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] },
        { text: "o'neil", change: { language: Option.some('en'), transform: { case: 'capitalize' as const } }, transformed: "O'neil", offsets: [0, 1, 2, 3, 4, 5, 6] },
        { text: '3rd', change: { language: Option.some('en'), transform: { case: 'capitalize' as const } }, transformed: '3rd', offsets: [0, 1, 2, 3] },
        { text: '\u{1C6}ungla', change: { transform: { case: 'capitalize' as const } }, transformed: '\u{1C5}ungla', offsets: [0, 1, 2, 3, 4, 5, 6] },
        { text: 'e\u{301}te\u{301}', change: { language: Option.some('fr'), transform: { case: 'capitalize' as const } }, transformed: 'E\u{301}te\u{301}', offsets: [0, 1, 2, 3, 4, 5] },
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
            const face = yield* Face.open(Face.Source.make({ data: syntheticFont() }));
            const style = yield* CharacterStyle.merge(CharacterStyle.make({}), change);
            const paragraph = yield* Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style, font: FontStack.of([face]) })]);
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
            const face = yield* Face.open(Face.Source.make({ data: syntheticFont() }));
            const [head, tail] = yield* Effect.all([CharacterStyle.merge(CharacterStyle.make({}), { transform: { case: first } }), CharacterStyle.merge(CharacterStyle.make({}), { transform: { case: second } })]);
            const paragraph = yield* Paragraph.of(text, ParagraphStyle.make({}), [
                Paragraph.Styled.Text({ span: Span.make({ start: 0, end: cut }), style: head, font: FontStack.of([face]) }),
                Paragraph.Styled.Text({ span: Span.make({ start: cut, end: text.length }), style: tail, font: FontStack.of([face]) }),
            ]);
            assert.strictEqual(paragraph.text, transformed);
        }),
    );
});
