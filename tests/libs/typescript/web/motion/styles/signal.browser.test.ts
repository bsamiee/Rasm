import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Duration, Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page } from 'vitest/browser';
import { SignalCases } from '#/styles/signal.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof SignalCases)[keyof typeof SignalCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.scaled({ visualDuration: '200 millis', ratio: 2, bounce: 0, cycle: Duration.seconds(10) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const dial = page.getByRole('img', { name: 'Dial' }).element();
    return { dial, phase: () => Number.parseFloat(getComputedStyle(dial).getPropertyValue('--phase')), moves: animationsOf(dial) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { mode: 'infinite', state: SignalCases.infinite, phases: [0.25, 0.5, 0.875] },
    { mode: 'alternate', state: SignalCases.alternate, phases: [0.5, 1, 0.25] },
])(
    'runs through one $mode cycle of the theme ',
    Effect.fnUntraced(function* ({ state, phases }) {
        const { phase, moves } = yield* open(state, 'system');
        const read = yield* Effect.forEach(['2500 millis', '5 seconds', '8750 millis'] as const, (time) => Effect.map(moves.seek({ elapsed: time }), phase));
        assert.deepStrictEqual(read, phases);
    }),
);

it.effect(
    'runs once and stays at its end',
    Effect.fnUntraced(function* () {
        const { phase, moves } = yield* open(SignalCases.once, 'system');
        const read = yield* Effect.forEach([0, 0.25, 1, 2], (share) => Effect.map(moves.seek({ progress: share }), phase));
        assert.deepStrictEqual(read, [0, 0.25, 1, 1]);
    }),
);

it.effect(
    'follows the element through the frame it scrolls in',
    Effect.fnUntraced(function* () {
        const { phase } = yield* open(SignalCases.progress, 'system');
        const frame = page.getByRole('region', { name: 'Frame' }).element();
        yield* Effect.forEach(
            [
                [100, 0],
                [250, 0.5],
                [400, 1],
            ] as const,
            ([top, share]) =>
                Effect.promise(() => {
                    frame.scrollTop = top;
                    return expect.poll(phase).toBeCloseTo(share, 2);
                }),
        );
    }),
);

it.effect.each([
    { state: SignalCases.infinite, held: ['paused', 0] },
    { state: SignalCases.alternate, held: ['paused', 0] },
    { state: SignalCases.once, held: ['finished', 1] },
    { state: SignalCases.timed, held: ['finished', 1] },
    { state: SignalCases.resting, held: ['paused', 0.4] },
])(
    'stands $held.0 at $held.1 under reduced motion',
    Effect.fnUntraced(function* ({ state, held }) {
        const { dial, phase } = yield* open(state, 'reduced');
        assert.deepStrictEqual([...dial.getAnimations().map(({ playState }) => playState), phase()], held);
    }),
);
