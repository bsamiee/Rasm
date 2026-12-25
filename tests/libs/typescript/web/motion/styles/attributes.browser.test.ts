import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Duration, Effect, Number } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page } from 'vitest/browser';
import { AttributesCases } from '#/styles/attributes.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof AttributesCases)[keyof typeof AttributesCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.of({ visualDuration: '200 millis', ratio: 2, bounce: 0, cycle: Duration.seconds(10) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const mark = page.elementLocator(container).getByLabelText('Mark').element();
    const read = () => {
        const { opacity, strokeDashoffset, translate } = getComputedStyle(mark);
        return { opacity: globalThis.Number.parseFloat(opacity), dash: globalThis.Number.parseFloat(strokeDashoffset), down: globalThis.Number.parseFloat(translate.split(' ')[1] ?? '0') };
    };
    return { mark, read, moves: animationsOf(mark) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'breathes there and back once in a cycle of the theme, and rests where motion is reduced',
    Effect.fnUntraced(function* () {
        const seen = yield* open(AttributesCases.breathe, 'system').pipe(
            Effect.flatMap(({ read, moves }) => Effect.forEach(['0 seconds', '5 seconds', '10 seconds'] as const, (elapsed) => Effect.map(moves.seek({ elapsed }), () => read().opacity))),
            Effect.scoped,
        );
        assert.deepStrictEqual(seen, [1, 0.45, 1]);
        const still = yield* open(AttributesCases.breathe, 'reduced');

        assert.deepStrictEqual([still.read().opacity, ...still.mark.getAnimations().map(({ playState }) => playState)], [1, 'paused']);
    }),
);

it.effect(
    'draws an outline from nothing at all to its whole length, and shows it whole where motion is reduced',
    Effect.fnUntraced(function* () {
        const seen = yield* open(AttributesCases.draw, 'system').pipe(
            Effect.flatMap(({ read, moves }) => Effect.forEach([0, 1], (progress) => Effect.map(moves.seek({ progress }), read))),
            Effect.scoped,
        );
        assert.deepStrictEqual(
            seen.map(({ opacity, dash }) => ({ opacity, dash })),
            [
                { opacity: 0, dash: 1 },
                { opacity: 1, dash: 0 },
            ],
        );
        const still = yield* open(AttributesCases.draw, 'reduced');

        yield* Effect.promise(() => expect.poll(() => still.read().dash).toBe(0));
    }),
);

it.effect.each([
    { policy: 'system', down: 40 },
    { policy: 'reduced', down: 0 },
])(
    'reveals an element as it scrolls in, from $down px below its place where motion is $policy',
    Effect.fnUntraced(function* ({ policy, down }) {
        const { read } = yield* open(AttributesCases.reveal, policy);
        const frame = page.getByRole('region', { name: 'Frame' }).element();
        const at = (top: number, share: number) =>
            Effect.promise(() => {
                frame.scrollTop = top;
                return expect.poll(() => [read().opacity, read().down].map(Number.round(2))).toStrictEqual([share, down * (1 - share)]);
            });

        yield* at(100, 0);
        yield* at(150, 0.5);
        yield* at(200, 1);
    }),
);

it.effect.each([
    { dir: 'ltr', side: 'left' },
    { dir: 'rtl', side: 'right' },
] as const)(
    'grows a bar with the scroll of its frame, from the $side in $dir text',
    Effect.fnUntraced(function* ({ dir, side }) {
        const { mark } = yield* open(AttributesCases.progress, 'system');
        const frame = page.getByRole('region', { name: 'Frame' }).element();
        frame.setAttribute('dir', dir);
        const place = mark.getBoundingClientRect()[side];
        const at = (top: number, width: number) =>
            Effect.promise(() => {
                frame.scrollTop = top;
                return expect.poll(() => Math.round(mark.getBoundingClientRect().width)).toBe(width);
            });
        yield* at(0, 0);
        yield* at(200, 50);
        yield* at(400, 100);

        assert.approximately(mark.getBoundingClientRect()[side], dir === 'ltr' ? place : frame.getBoundingClientRect().right, 20);
    }),
);

it.effect.each([
    { policy: 'system', enters: 40, leaves: -20 },
    { policy: 'reduced', enters: 0, leaves: 0 },
])(
    'fades an element in at one edge of its frame and out at the other, and shows it whole while it holds the focus, where motion is $policy',
    Effect.fnUntraced(function* ({ policy, enters, leaves }) {
        const { read } = yield* open(AttributesCases.through, policy);
        const frame = page.getByRole('region', { name: 'Frame' }).element();
        const at = (top: number, opacity: number, down: number) =>
            Effect.promise(() => {
                frame.scrollTop = top;
                return expect.poll(() => [read().opacity, read().down].map(Number.round(2))).toStrictEqual([opacity, down]);
            });
        yield* at(150, 0.5, enters / 2);
        yield* at(250, 1, 0);
        yield* at(350, 0.6, leaves / 2);
        page.getByRole('button', { name: 'Open' }).element().focus({ preventScroll: true });

        yield* at(350, 1, 0);
    }),
);
