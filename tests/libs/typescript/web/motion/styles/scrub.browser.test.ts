import { expect, it } from '@effect/vitest';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { motion } from '#/mount.browser';
import { ScrubCases } from '#/styles/scrub.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = motion.mount(MotionScheme.default, '@keyframes door { 0% { translate: 0; } 50% { translate: 80px; } 100% { translate: 100px; } }');

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([{ policy: 'system' }, { policy: 'reduced' }])(
    'holds any keyframes at the place a hand gives, both ends included, where motion is $policy',
    Effect.fnUntraced(function* ({ policy }) {
        yield* open(ScrubCases.door, policy);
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
