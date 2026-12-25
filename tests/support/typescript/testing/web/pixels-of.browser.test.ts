import { assert, expect, it } from '@effect/vitest';
import { Cause, Effect } from 'effect';
import { attachElement } from '#/web/attach-element';
import { pixelsOf } from '#/web/pixels-of';

// --- [FIXTURES] ------------------------------------------------------------------------

const draw = (style: string) =>
    Effect.flatMap(attachElement('div'), (element) =>
        Effect.andThen(
            Effect.sync(() => element.setAttribute('style', style)),
            pixelsOf(element),
        ),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads both halves of a box at its corners and by steps, and no point outside it',
    Effect.fnUntraced(function* () {
        const { at, sample } = yield* draw('width: 20px; height: 10px; background: linear-gradient(90deg, lime 50%, red 50%)');

        assert.deepStrictEqual(
            [at(0, 0), at(19.5, 9.5)],
            [
                [0, 255, 0],
                [255, 0, 0],
            ],
        );
        assert.deepStrictEqual(sample(10), [
            [0, 255, 0],
            [255, 0, 0],
        ]);
        [
            [-1, 0],
            [20, 0],
            [0, 10],
        ].forEach(([x = 0, y = 0]) => {
            expect(() => at(x, y), `${x}, ${y}`).toThrow(/out of bounds/v);
        });
    }),
);

it.effect.each(['display: none', 'height: 0', 'width: 20px; height: 0.4px', 'width: 101vw; height: 1px', 'height: 101vh'])(
    'refuses an element of { %s }, which no picture holds whole',
    Effect.fnUntraced(function* (style) {
        const refusal = yield* Effect.flip(Effect.sandbox(draw(style)));

        assert.match(Cause.pretty(refusal), /<div> of [\d.]+ by [\d.]+ draws nothing, or more than the page/v);
    }),
);
