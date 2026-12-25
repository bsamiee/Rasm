import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Duration, Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { PresenceCases } from '#/presence.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const slow = Transition.bezier('10 minutes', [0.4, 0, 0.6, 1]);

const along = (progress: number) => slow.between(0, 1)(slow.timing().duration * progress).value;

const shown = (node: Element) => {
    const { opacity, translate } = getComputedStyle(node);
    return { opacity: Number.parseFloat(opacity), across: Number.parseFloat(translate) || 0 };
};

const open = Effect.fnUntraced(function* (state: (typeof PresenceCases)[keyof typeof PresenceCases], policy: string = 'system', transition: Transition = slow) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => transition), stagger: Duration.millis(70) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    return container;
});

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const room = (title: string) => page.getByRole('listitem', { includeHidden: true }).filter({ hasText: title });

const settled = (count: string) => Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent(count));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'moves a closed item out while its neighbors stay the same elements, then drops it',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.slide);
        const [first, closing, last] = container.querySelectorAll('li');
        assert(first !== undefined && closing !== undefined);
        yield* press('Close Reading room');
        const exit = animationsOf(closing);
        yield* exit.seek({ progress: 0.2 });

        assert.isTrue(closing.inert);
        assert.approximately(shown(closing).opacity, 1 - along(0.2), 1e-3);
        assert.approximately(shown(closing).across, 32 * along(0.2), 1e-2);
        yield* exit.finish;
        yield* settled('1');
        assert.deepStrictEqual([...container.querySelectorAll('li')], [first, last]);
    }),
);

it.effect(
    'turns an item that returns during its exit back from where it is, in the same element',
    Effect.fnUntraced(function* () {
        yield* open(PresenceCases.slide);
        const leaving = room('Reading room').element();
        yield* press('Close Reading room');
        const moves = animationsOf(leaving);
        yield* moves.seek({ progress: 0.1 });
        const reached = 1 - along(0.1);
        yield* press('Open a room');
        yield* moves.seek({ progress: 0 });

        assert.approximately(shown(leaving).opacity, reached, 0.01);
        yield* moves.finish;
        assert.strictEqual(shown(leaving).opacity, 1);
        yield* settled('0');
        assert.strictEqual(room('Reading room').element(), leaving);
    }),
);

it.effect(
    'draws the first items at rest and fades a later one in',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.fade);
        assert.deepStrictEqual(container.getAnimations({ subtree: true }), []);
        yield* press('Open a room');
        const added = room('Archive').element();
        yield* animationsOf(added).seek({ progress: 0 });

        assert.strictEqual(shown(added).opacity, 0);
        assert.deepStrictEqual(room('Courtyard').element().getAnimations(), []);
    }),
);

it.effect(
    'starts each item a stagger after the one before it where its first items appear',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.appear);
        const delays = [...container.querySelectorAll('li')].map((item) => item.getAnimations()[0]?.effect?.getComputedTiming().delay);

        assert.deepStrictEqual(delays, [0, 70, 140]);
    }),
);

it.effect(
    'fades without moving in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.slide, 'reduced');
        const closing = room('Reading room').element();
        yield* press('Close Reading room');
        yield* animationsOf(container).seek({ progress: 0.2 });

        assert.approximately(shown(closing).opacity, 1 - along(0.2), 1e-3);
        assert.strictEqual(shown(closing).across, 0);
    }),
);

// --- [STAGGER]

const waits = (container: Element) => [...container.querySelectorAll('li')].map((item) => item.getAnimations()[0]?.effect?.getComputedTiming().delay ?? 0);

it.effect.each([
    { origin: 'the last', state: PresenceCases.fromLast, delays: [280, 210, 140, 70, 0] },
    { origin: 'the center', state: PresenceCases.fromCenter, delays: [140, 70, 0, 70, 140] },
    { origin: 'both edges', state: PresenceCases.fromEdges, delays: [0, 70, 140, 70, 0] },
])(
    'starts a list from $origin',
    Effect.fnUntraced(function* ({ state, delays }) {
        const container = yield* open(state);

        assert.deepStrictEqual(waits(container), delays);
    }),
);

it.effect(
    'starts the last of many items before the first has arrived',
    Effect.fnUntraced(function* () {
        const delays = waits(yield* open(PresenceCases.long, 'system', Transition.bezier('390 millis', [0.4, 0, 0.6, 1])));

        delays.forEach((delay, place) => {
            assert.approximately(delay, 10 * place, 0.01);
        });
        assert.lengthOf(delays, 40);
    }),
);

it.effect(
    'lets an item go at once, wherever it stands in a list that staggers',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.appear);
        yield* animationsOf(container).finish;
        const closing = room('Courtyard').element();
        yield* press('Close Courtyard');
        yield* Effect.promise(() => vi.waitUntil(() => closing.getAnimations().length > 0));

        assert.deepStrictEqual([...new Set(closing.getAnimations().map(({ effect }) => effect?.getComputedTiming().delay))], [0]);
    }),
);
