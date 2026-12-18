import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Ruby } from '@rasm/typography/composition/ruby';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Array, Effect, Layer, Option, Order } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeParagraph = (text: string, face: Face, character?: CharacterStyle) =>
    Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: character ?? CharacterStyle.make({ size: 16, language: Option.some('en') }), font: FontStack.of([face]) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Ruby', (methods) => {
    methods.effect(
        'lays out inline alternating Ruby annotations above and below the base run',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const baseA = yield* makeParagraph('Base', inter);
            const noteA = yield* makeParagraph('note', inter, CharacterStyle.make({ size: 8, language: Option.some('en') }));
            const noteB = yield* makeParagraph('sub', inter, CharacterStyle.make({ size: 8, language: Option.some('en') }));
            const ruby = Ruby.of(
                [baseA],
                [
                    { annotations: [noteA], position: 'alternate' },
                    { annotations: [noteB], position: 'alternate' },
                ],
            );
            const inlineRuby = ruby.inline(BidiInfo.of('x\u{FFFC}y', Option.some('LTR')), 1);
            assert.isAbove(inlineRuby.width, 0);
            assert.deepStrictEqual(
                Array.sort(
                    inlineRuby.runs.map(({ y }) => Math.sign(y)),
                    Order.Number,
                ),
                [-1, 0, 1],
            );
        }),
    );
});
