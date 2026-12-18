import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { TextPath } from '@rasm/typography/composition/text-path';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('TextPath', (methods) => {
    methods.effect(
        'warps glyph origins along left and right sides of a path',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const descenderPara = yield* Paragraph.of('pgyq', ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of('pgyq'), style: CharacterStyle.make({ size: 24, language: Option.some('en') }), font: FontStack.of([inter]) })]);
            const [descenderLine] = descenderPara.compose(300);

            const curve = Path.fromShape(Path.Shape.cases.Line.make({ x1: 0, y1: 0, x2: 200, y2: 0 }));
            const onLeft = TextPath.of(descenderLine, curve, { side: 'left' });
            const onRight = TextPath.of(descenderLine, curve, { side: 'right' });
            assert.strictEqual(onLeft.length, 4);
            assert.strictEqual(onRight.length, 4);
            const [firstOnLeft, secondOnLeft] = onLeft;
            assert.isDefined(firstOnLeft);
            assert.isDefined(secondOnLeft);
            assert.closeTo(firstOnLeft.warp(Point.of(0, 0)).x, 0, 1e-6);
            assert.isAbove(secondOnLeft.warp(Point.of(0, 0)).x, 0);
            const [firstOnRight, secondOnRight] = onRight;
            assert.isDefined(firstOnRight);
            assert.isDefined(secondOnRight);
            assert.closeTo(firstOnRight.warp(Point.zero).x, 200, 1e-6);
            assert.closeTo(secondOnRight.warp(Point.zero).x, 200 - secondOnLeft.warp(Point.zero).x, 1e-6);
        }),
    );
});
