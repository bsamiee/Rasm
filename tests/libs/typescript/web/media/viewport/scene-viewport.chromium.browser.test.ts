import '@rasm/web-media/viewport/scene-viewport.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import type { CDPSession } from '@vitest/browser-playwright';
import { Effect } from 'effect';
import { expect, vi } from 'vitest';
import { cdp, page } from 'vitest/browser';
import { SceneViewportCases } from '#/viewport/scene-viewport.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'scrolls the page under a finger moving across it, and turns the model under one moving along it',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(SceneViewportCases.turning, { width: 400, height: 400, style: 'display: grid; block-size: 400px; margin-block-end: 1200px;' });
        const canvas = page.getByRole('img', { name: 'Painted box' });
        const finger = DeviceInput.touch(canvas);
        const front = Effect.map(pixelsOf(canvas.element()), ({ at }) => at(200, 133));
        yield* Effect.promise(() => vi.waitUntil(() => container.querySelector("[data-status='loaded']"), { timeout: 20_000 }));
        yield* finger.swipe({ x: 0, y: -120 });
        yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(50));
        window.scrollTo(0, 0);
        assert.deepStrictEqual(yield* front, [0, 0, 255]);
        yield* finger.press;
        yield* finger.move({ x: -100, y: 0 });

        assert.deepStrictEqual(yield* front, [255, 0, 0]);
        assert.strictEqual(window.scrollY, 0);
        yield* finger.release;
    }),
);

it.live(
    'brings the model nearer under two fingers moving apart, and leaves the page its size',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(SceneViewportCases.turning, { width: 400, height: 400, style: 'display: grid; block-size: 400px;' });
        const canvas = page.getByRole('img', { name: 'Painted box' });
        const blue = Effect.map(pixelsOf(canvas.element()), ({ sample }) => sample(10).filter(([red, , depth]) => depth > 200 && red < 50).length);
        yield* Effect.promise(() => vi.waitUntil(() => container.querySelector("[data-status='loaded']"), { timeout: 20_000 }));
        const before = yield* blue;
        const { left = 0, top = 0 } = window.frameElement?.getBoundingClientRect() ?? {};
        const session: CDPSession = cdp();
        yield* Effect.promise(() => session.send('Input.synthesizePinchGesture', { x: left + 200, y: top + 200, scaleFactor: 1.5, gestureSourceType: 'touch' }));

        assert.strictEqual(window.top?.visualViewport?.scale, 1);
        assert.isAbove(yield* blue, 1.5 * before);
    }),
);
