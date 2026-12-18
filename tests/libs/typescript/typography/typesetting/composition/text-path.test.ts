import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { TextPath } from '@rasm/typography/composition/text-path';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Effect, Layer } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FONT = syntheticFont({ glyphs: [{ name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 }] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const setOnPath = Effect.fnUntraced(function* (points: readonly Point[], options?: Parameters<typeof TextPath.of>[2]) {
    const face = yield* Face.open(Face.Source.make({ data: FONT }));
    const paragraph = yield* Paragraph.of('AA', ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of('AA'), style: CharacterStyle.make({ size: 8 }), font: FontStack.of([face]) })]);
    const [line] = paragraph.compose(100);
    return TextPath.of(line, Path.fromPolygons([points], false), options);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto), { excludeTestServices: true })('TextPath', (methods) => {
    methods.effect.each([
        { side: 'left' as const, transforms: [Transform.make({ a: 8, b: 0, c: 0, d: -8, e: 0, f: 0 }), Transform.make({ a: 8, b: 0, c: 0, d: -8, e: 4, f: 0 })] },
        { side: 'right' as const, transforms: [Transform.make({ a: -8, b: 0, c: 0, d: 8, e: 8, f: 0 }), Transform.make({ a: -8, b: 0, c: 0, d: 8, e: 4, f: 0 })] },
    ])(
        'orients each glyph along the tangent of a straight path on its $side side',
        Effect.fnUntraced(function* ({ side, transforms }) {
            assert.deepStrictEqual(
                (yield* setOnPath([Point.of(0, 0), Point.of(8, 0)], { side })).map(({ transform }) => transform),
                transforms,
            );
        }),
    );

    methods.effect.each([
        { start: 2, origins: [2, 6] },
        { start: 3, origins: [3] },
        { start: -3, origins: [1] },
    ])(
        'drops each glyph whose advance midpoint falls off an 8 px path at startOffset $start',
        Effect.fnUntraced(function* ({ start, origins }) {
            assert.deepStrictEqual(
                (yield* setOnPath([Point.of(0, 0), Point.of(8, 0)], { start })).map(({ transform }) => [transform.e, transform.f]),
                origins.map((e) => [e, 0]),
            );
        }),
    );

    methods.effect.each([
        {
            name: 'around a corner',
            points: [Point.of(0, 0), Point.of(4, 0), Point.of(4, 64)],
            warped: [
                [Point.of(0, 0), Point.of(4, 4), Point.of(4, -8)],
                [Point.of(4, 0), Point.of(4, 8), Point.of(12, 4)],
            ],
        },
        { name: 'past the path end along its end tangent', points: [Point.of(0, 0), Point.of(4, 0)], warped: [[Point.of(0, 0), Point.of(8, 0), Point.of(4, -8)]] },
    ])(
        'warps glyph outline points $name',
        Effect.fnUntraced(function* ({ points, warped }) {
            assert.deepStrictEqual(
                (yield* setOnPath(points)).map(({ warp }) => [Point.of(0, 0), Point.of(1, 0), Point.of(1 / 2, 1)].map(warp)),
                warped,
            );
        }),
    );
});
