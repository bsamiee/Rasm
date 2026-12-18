import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Caret } from '@rasm/typography/composition/caret';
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
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Caret', (methods) => {
    methods.effect(
        'computes caret positions, edge hit affinities, and selection geometry',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const descenderPara = yield* Paragraph.of('pgyq', ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of('pgyq'), style: CharacterStyle.make({ size: 24, language: Option.some('en') }), font: FontStack.of([inter]) })]);
            const [descenderLine] = descenderPara.compose(300);

            const caret = Caret.of(descenderPara, descenderLine);
            assert.strictEqual(caret.positions.length, 5);
            const startHit = caret.hit(0);
            assert.strictEqual(startHit.offset, 0);
            assert.strictEqual(startHit.affinity, 'after');
            const endHit = caret.hit(descenderLine.advance());
            assert.strictEqual(endHit.offset, 4);
            assert.strictEqual(endHit.affinity, 'before');
            const selection = caret.selection(Span.make({ start: 1, end: 3 }));
            const [, startSelection, , endSelection] = caret.positions;
            assert.isDefined(startSelection);
            assert.isDefined(endSelection);
            assert.deepStrictEqual(selection, [{ start: startSelection.x, end: endSelection.x }]);
        }),
    );
});
