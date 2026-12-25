import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/comparison.css';
import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, MutableRef } from 'effect';
import { page } from 'vitest/browser';
import { ComparisonCases } from '#/view/comparison.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { travel: { x: 0, y: -120 }, scrolled: true, reads: 'Original 75% and Edited 25%' },
    { travel: { x: -100, y: -10 }, scrolled: false, reads: 'Original 25% and Edited 75%' },
    { travel: { x: 0, y: 0 }, scrolled: false, reads: 'Original 50% and Edited 50%' },
])(
    'gives a finger that travels $travel to the page or to the divider, never to both',
    Effect.fnUntraced(function* ({ travel, scrolled, reads }) {
        yield* openCase(ComparisonCases.uneven, { style: 'inline-size: 400px; padding-block: 200px 2000px' });
        const divider = page.getByRole('slider', { name: 'Divider' });
        const moves = MutableRef.make(0);
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                const observer = new MutationObserver(() => {
                    MutableRef.increment(moves);
                });
                observer.observe(divider.element(), { attributeFilter: ['aria-valuetext'] });
                return observer;
            }),
            (observer) => Effect.sync(() => observer.disconnect()),
        );
        const finger = DeviceInput.touch(page.getByRole('group', { name: 'Facade before and after' }));
        yield* travel.x === 0 && travel.y === 0 ? finger.tap : Effect.all([finger.press, finger.travel(travel), Effect.sleep('100 millis'), finger.release], { discard: true });
        yield* Effect.promise(() => expect.poll(() => [window.scrollY > 0, divider.element().getAttribute('aria-valuetext')]).toStrictEqual([scrolled, reads]));

        assert.strictEqual(MutableRef.get(moves) > 0, !scrolled);
    }),
);
