import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('text transforms via Paragraph.of', (methods) => {
    methods.effect.each([
        { label: 'Turkish uppercase i', text: 'i', language: 'tr', transform: { case: 'uppercase' as const, fullWidth: false, fullSizeKana: false }, expected: '\u{0130}' },
        { label: 'Greek final sigma', text: 'ΟΔΟΣ', language: 'el', transform: { case: 'lowercase' as const, fullWidth: false, fullSizeKana: false }, expected: 'οδος' },
        { label: 'Dutch IJ digraph capitalize', text: 'ijssel', language: 'nl', transform: { case: 'capitalize' as const, fullWidth: false, fullSizeKana: false }, expected: 'IJssel' },
        { label: 'math-auto italic x', text: 'x', language: 'en', transform: { case: 'math-auto' as const, fullWidth: false, fullSizeKana: false }, expected: '\u{1D465}' },
        { label: 'full-width ASCII', text: 'ab', language: 'ja', transform: { case: 'none' as const, fullWidth: true, fullSizeKana: false }, expected: 'ａｂ' },
        { label: 'full-size Kana', text: 'ぁぃ', language: 'ja', transform: { case: 'none' as const, fullWidth: false, fullSizeKana: true }, expected: 'あい' },
    ] as const)(
        'transforms $label and maintains source offsets',
        Effect.fnUntraced(function* ({ text, language, transform, expected }) {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const paragraph = yield* Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ language: Option.some(language), transform }), font: FontStack.of([inter]) })]);
            assert.strictEqual(paragraph.text, expected);
            assert.strictEqual(paragraph.offset(0), 0);
            assert.strictEqual(paragraph.offset(text.length), expected.length);
        }),
    );

    methods.effect(
        'shifts post-expansion source offsets accurately for German eszett',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const paragraph = yield* Paragraph.of('straße!', ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of('straße!'), style: CharacterStyle.make({ language: Option.some('de'), transform: { case: 'uppercase', fullWidth: false, fullSizeKana: false } }), font: FontStack.of([inter]) })]);
            assert.strictEqual(paragraph.text, 'STRASSE!');
            assert.strictEqual(paragraph.offset(5), 6);
            assert.strictEqual(paragraph.offset(7), 8);
        }),
    );
});
