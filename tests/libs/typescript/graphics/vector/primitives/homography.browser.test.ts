import { assert, describe, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Box } from '@rasm/vector/primitives/box';
import { Homography } from '@rasm/vector/primitives/homography';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Option } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Homography, () => {
    it.effect(
        'lays the corners of an element onto the screen in a photograph',
        Effect.fnUntraced(function* () {
            const element = Quad.fromBox(Box.make({ x: 0, y: 0, width: 200, height: 100 }));
            const photographed = Quad.make({ upperLeft: Point.of(60, 40), upperRight: Point.of(290, 85), lowerLeft: Point.of(35, 210), lowerRight: Point.of(330, 260) });
            const screen = yield* attachElement('div');
            Object.assign(screen.style, { position: 'fixed', inset: '0 auto auto 0', inlineSize: '200px', blockSize: '100px', transformOrigin: '0 0', transform: Option.getOrThrow(Homography.between(element, photographed)).toCss() });
            const landed = element.corners.map(({ x, y }) => {
                const marker = document.createElement('i');
                Object.assign(marker.style, { position: 'absolute', left: `${x}px`, top: `${y}px` });
                screen.append(marker);
                const { left, top } = marker.getBoundingClientRect();
                return Point.of(left, top);
            });
            assert.deepStrictEqual(
                Array.zip(landed, photographed.corners).filter(([corner, target]) => Point.distance(corner, target) > 1 / 64),
                [],
            );
        }),
    );
});
