import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';
import { PresenceCases } from '#/presence.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const animate = Effect.fnUntraced(function* (policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    return container;
});

const open = (state: (typeof PresenceCases)[keyof typeof PresenceCases], policy = 'system') => Effect.tap(animate(policy), (container) => BrowserCase.mount(state, container));

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const room = (title: string) => page.getByRole('listitem', { includeHidden: true }).filter({ hasText: title });

const settled = (count: string) => Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent(count));

const opacity = (node: Element) => Number.parseFloat(getComputedStyle(node).opacity);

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
        assert.isTrue(opacity(closing) > 0 && opacity(closing) < 1);
        assert.isAbove(Number.parseFloat(getComputedStyle(closing).translate), 0);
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
        const reached = opacity(leaving);
        yield* press('Open a room');
        yield* moves.seek({ progress: 0 });

        assert.approximately(opacity(leaving), reached, 0.01);
        yield* moves.finish;
        assert.strictEqual(opacity(leaving), 1);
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

        assert.strictEqual(opacity(added), 0);
        assert.deepStrictEqual(room('Courtyard').element().getAnimations(), []);
    }),
);

it.effect(
    'starts each item a stagger after the one before it where its first items appear',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.appear);
        const delays = [...container.querySelectorAll('li')].map((item) => item.getAnimations()[0]?.effect?.getComputedTiming().delay);

        assert.deepStrictEqual(delays, [0, 40, 80]);
    }),
);

it.effect(
    'fades without moving in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const container = yield* open(PresenceCases.slide, 'reduced');
        const closing = room('Reading room').element();
        yield* press('Close Reading room');
        yield* animationsOf(container).seek({ progress: 0.2 });

        assert.isTrue(opacity(closing) > 0 && opacity(closing) < 1);
        assert.strictEqual(Number.parseFloat(getComputedStyle(closing).translate), 0);
    }),
);
