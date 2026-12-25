import { assert, it, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Effect } from 'effect';
import { ShaderCases } from '#/shader.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'shows its fallback under the text of its host for good where no WebGL is found',
    Effect.fnUntraced(function* () {
        const { getContext } = OffscreenCanvas.prototype;
        vi.spyOn(OffscreenCanvas.prototype, 'getContext').mockImplementation(function open(this: OffscreenCanvas, ...request: Parameters<typeof getContext>) {
            return request[0] === 'webgl2' ? null : Reflect.apply(getContext, this, request);
        });
        yield* attachElement('style', { textContent: ':root { --color-canvas: rgb(0 255 0); --color-accent-tint: rgb(0 255 0); }' });
        const { container } = yield* openCase(ShaderCases.drift, { style: 'inline-size: 320px' });
        yield* Effect.sleep('200 millis');
        assert.deepStrictEqual((yield* pixelsOf(container)).at(20, 20), [0, 255, 0]);
        assert.notProperty(container.querySelector('canvas')?.dataset, 'drawn');
        assert.strictEqual(document.elementFromPoint(container.offsetLeft + 160, container.offsetTop + 128)?.textContent, 'Harbour Library');
    }, Effect.scoped),
);
