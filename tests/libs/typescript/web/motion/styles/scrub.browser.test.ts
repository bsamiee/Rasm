import '@rasm/web-motion/styles/motion.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';
import { ScrubCases } from '#/styles/scrub.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([{ policy: 'system' }, { policy: 'reduced' }])(
    'holds any keyframes at the place a hand gives, both ends included, where motion is $policy',
    Effect.fnUntraced(function* ({ policy }) {
        yield* attachElement('style', { textContent: `${MotionScheme.default.toCss()} @keyframes door { 0% { translate: 0; } 50% { translate: 80px; } 100% { translate: 100px; } }` });
        const container = yield* attachElement('main');
        container.dataset['motion'] = policy;
        yield* BrowserCase.mount(ScrubCases.door, container);
        const door = page.getByRole('img', { name: 'Door' }).element();
        const { left } = door.getBoundingClientRect();
        const moved = (to: number, across: number) =>
            Effect.promise(async () => {
                await userEvent.fill(page.getByRole('slider', { name: 'Open' }), `${to}`);

                await expect.poll(() => Math.round(door.getBoundingClientRect().left - left)).toBe(across);
            });

        yield* moved(0.25, 40);
        yield* moved(0.75, 90);
        yield* moved(1.5, 100);
        yield* moved(-0.5, 0);
    }),
);
