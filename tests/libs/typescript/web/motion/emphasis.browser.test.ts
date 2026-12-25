import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Array, Effect, Record } from 'effect';
import { TestClock } from 'effect/testing';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { EmphasisCases } from '#/emphasis.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof EmphasisCases)[keyof typeof EmphasisCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const badge = page.getByRole('img', { name: 'Badge' }).element();
    return { badge, moves: animationsOf(badge), press: Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Count up' }))) };
});

const runs = (badge: Element) => badge.getAnimations().map(({ effect }) => effect?.getComputedTiming().iterations);

const expectEventually = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read).toStrictEqual(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { offset: 'a scale', state: EmphasisCases.pulse, read: (badge: Element) => badge.getBoundingClientRect().width, seen: [100, 120, 100] },
    { offset: 'an opacity', state: EmphasisCases.flash, read: (badge: Element) => 100 * Number.parseFloat(getComputedStyle(badge).opacity), seen: [80, 40, 40] },
    { offset: 'its phase', state: EmphasisCases.fill, read: (badge: Element) => 100 * Number.parseFloat(getComputedStyle(badge).getPropertyValue('--phase')), seen: [0, 50, 100] },
])(
    'goes to $offset and back for a change, and plays nothing as it appears',
    Effect.fnUntraced(function* ({ state, read, seen }) {
        const { badge, moves, press } = yield* open(state, 'system');
        const rest = read(badge);
        assert.deepStrictEqual(runs(badge), []);
        yield* press;
        yield* expectEventually(() => runs(badge).length, 1);
        const shown = yield* Effect.forEach(state === EmphasisCases.flash ? [0, 0.25, 0.75] : [0, 0.5, 0.9999], (progress) => Effect.map(moves.seek({ progress }), () => Math.round(read(badge))));
        yield* moves.finish;

        assert.deepStrictEqual(shown, seen);
        assert.strictEqual(read(badge), rest);
    }),
);

it.effect(
    'swings to both sides, less each time',
    Effect.fnUntraced(function* () {
        const { badge, moves, press } = yield* open(EmphasisCases.shake, 'system');
        const { left } = badge.getBoundingClientRect();
        yield* press;
        yield* expectEventually(() => runs(badge), [1]);
        const swings = yield* Effect.forEach(
            Array.makeBy(6, (half) => (half + 0.5) / 6),
            (progress) => Effect.map(moves.seek({ progress }), () => badge.getBoundingClientRect().left - left),
        );

        swings.forEach((swing, half) => {
            assert.approximately(swing, 6 * (-1) ** half * (1 - (half + 0.5) / 6), 0.5);
        });
    }),
);

it.effect(
    'passes over changes within its cooldown',
    Effect.fnUntraced(function* () {
        const { badge, press } = yield* open(EmphasisCases.cooled, 'system');
        yield* press;
        yield* expectEventually(() => runs(badge), [1]);
        yield* TestClock.adjust('4999 millis');
        yield* press;
        yield* expectEventually(() => runs(badge), [1]);
        yield* TestClock.adjust('1 millis');
        yield* press;

        yield* expectEventually(() => runs(badge), [1, 1]);
    }),
);

it.effect(
    'repeats while its condition holds, and ends with the run it is in',
    Effect.fnUntraced(function* () {
        const { badge, moves, press } = yield* open(EmphasisCases.endless, 'system');
        yield* press;
        yield* expectEventually(() => runs(badge), [1]);
        const first = badge.getAnimations();
        yield* moves.finish;
        yield* Effect.promise(() => vi.waitUntil(() => badge.getAnimations().some((animation) => !first.includes(animation))));
        yield* press;
        yield* Effect.promise(() => vi.waitUntil(() => page.getByRole('status').element().textContent === '2'));
        assert.deepStrictEqual(runs(badge), [1]);
        yield* moves.finish;

        yield* expectEventually(() => runs(badge), []);
    }),
);

it.effect.each([
    { move: 'a shake', state: EmphasisCases.shake, played: 0 },
    { move: 'an endless swing', state: EmphasisCases.endless, played: 0 },
    { move: 'a flash', state: EmphasisCases.flash, played: 1 },
])(
    'plays $played of $move in a region that reduces motion',
    Effect.fnUntraced(function* ({ state, played }) {
        const { badge, press } = yield* open(state, 'reduced');
        yield* press;
        yield* Effect.promise(() => vi.waitUntil(() => page.getByRole('status').element().textContent === '1'));

        assert.lengthOf(runs(badge), played);
    }),
);

it.effect(
    'stops repeating once somebody turns motion off',
    Effect.fnUntraced(function* () {
        const { badge, moves, press } = yield* open(EmphasisCases.endless, 'system');
        yield* press;
        yield* Effect.promise(() => vi.waitUntil(() => badge.getAnimations().length > 0));
        yield* emulateMedia({ reducedMotion: 'reduce' });
        yield* moves.finish;

        yield* expectEventually(() => runs(badge), []);
    }),
);
