import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Decoration } from '@rasm/typography/composition/decoration';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Number, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Decoration', (methods) => {
    methods.effect(
        'splits underlines around descenders with skipInk, draws line-through/overline, and places emphasis marks',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const descenderPara = yield* Paragraph.of('pgyq', ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of('pgyq'), style: CharacterStyle.make({ size: 24, language: Option.some('en') }), font: FontStack.of([inter]) })]);
            const [descenderLine] = descenderPara.compose(300);

            const skipAuto = Decoration.of(descenderLine, { kind: Decoration.Kind.Underline({ position: 'from-font', offset: 0 }), thickness: Option.none(), skipInk: 'auto' });
            const skipNone = Decoration.of(descenderLine, { kind: Decoration.Kind.Underline({ position: 'from-font', offset: 0 }), thickness: Option.none(), skipInk: 'none' });
            const strike = Decoration.of(descenderLine, { kind: Decoration.Kind.LineThrough({ offset: 0 }), thickness: Option.none(), skipInk: 'none' });
            const overline = Decoration.of(descenderLine, { kind: Decoration.Kind.Overline({ offset: 0 }), thickness: Option.none(), skipInk: 'none' });
            assert.strictEqual(skipNone.length, 1);
            const [unbroken] = skipNone;
            assert.isDefined(unbroken);
            assert.closeTo(unbroken.end - unbroken.start, descenderLine.advance(), 1e-6);
            assert.isAbove(skipAuto.length, skipNone.length);
            assert.isBelow(Number.sumAll(skipAuto.map(({ start, end }) => end - start)), descenderLine.advance());
            assert.strictEqual(strike.length, 1);
            assert.strictEqual(overline.length, 1);
            const marks = Decoration.emphasis(descenderPara, descenderLine, { mark: '•', position: 'over' });
            assert.strictEqual(marks.length, 4);
        }),
    );
});
