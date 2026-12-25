import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, Effect, Order } from 'effect';
import { PaintLayerCases } from '#/paint-layer.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'softens what lies behind it more and more toward one side',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: ':root { --color-neutral-text: rgb(0 0 0); --color-canvas: rgb(255 255 255); }' });
        const { container } = yield* openCase(PaintLayerCases.softeningEdge, { style: 'inline-size: 320px' });
        const { at } = yield* pixelsOf(container);
        const contrast = (y: number) => {
            const row = Array.makeBy(200, (step) => at(60 + step, y)[0]);
            return Array.max(row, Order.Number) - Array.min(row, Order.Number);
        };
        assert.isAbove(contrast(4), 250);
        assert.isBelow(contrast(230), 40);
    }, Effect.scoped),
);
