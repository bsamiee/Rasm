import '@rasm/web-motion/styles/motion.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Array, Effect, Number } from 'effect';
import { TestClock } from 'effect/testing';
import { page } from 'vitest/browser';
import { PressesCases } from '#/gestures/presses.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof PressesCases)[keyof typeof PressesCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const { container, keys, point, within } = yield* openCase(state);
    container.dataset['motion'] = policy;
    const pad = page.getByRole('group', { name: 'Pad' });
    const numbers = (name: string) => getComputedStyle(pad.element()).getPropertyValue(name).split(' ').map(globalThis.Number);
    const presses = () =>
        Array.chunksOf(numbers('--presses'), 4)
            .filter((press) => press.length === 4)
            .map((press) => ({ place: press.slice(0, 2).map(Number.round(2)), held: press[3] === -1 }));
    return { keys, at: within(pad), point, presses, depth: () => numbers('--press')[0] };
});

const settles = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 5000 }).toStrictEqual(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps the place of each press while a later one is held, wherever it is let go',
    Effect.fnUntraced(function* () {
        const { at, point, presses, depth } = yield* open(PressesCases.lasting, 'system');
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(450, 250), { keys: '[/MouseLeft]' });
        yield* point({ ...at(200, 100), keys: '[MouseLeft>]' });

        yield* settles(presses, [
            { place: [-0.5, -0.5], held: false },
            { place: [0, 0], held: true },
        ]);
        yield* settles(depth, 1);
        yield* point({ keys: '[/MouseLeft]' });
        yield* settles(depth, 0);
    }),
);

it.effect(
    'forgets a press once its lifetime has passed since it was let go',
    Effect.fnUntraced(function* () {
        const { at, point, presses } = yield* open(PressesCases.brief, 'system');
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' });
        yield* TestClock.adjust('1 second');
        yield* point({ keys: '[/MouseLeft]' });
        yield* settles(presses, [{ place: [-0.5, -0.5], held: false }]);
        yield* TestClock.adjust('199 millis');

        expect(presses()).toHaveLength(1);

        yield* TestClock.adjust('1 millis');

        expect(presses()).toStrictEqual([]);
    }),
);

it.effect(
    'gives up the oldest press past the count it holds',
    Effect.fnUntraced(function* () {
        const { at, point, presses } = yield* open(PressesCases.pair, 'system');
        yield* point({ ...at(100, 100), keys: '[MouseLeft]' });
        yield* point({ ...at(200, 100), keys: '[MouseLeft]' });
        yield* point({ ...at(300, 50), keys: '[MouseLeft]' });

        yield* settles(presses, [
            { place: [0, 0], held: false },
            { place: [0.5, -0.5], held: false },
        ]);
    }),
);

it.effect(
    'puts a press of the keyboard at the center of the control it ran',
    Effect.fnUntraced(function* () {
        const { keys, presses } = yield* open(PressesCases.lasting, 'system');
        yield* keys('{Tab}{Enter}');

        yield* settles(presses, [{ place: [0.75, 0.75], held: false }]);
    }),
);

it.effect(
    'records nothing in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { at, point, presses, depth } = yield* open(PressesCases.lasting, 'reduced');
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' });

        yield* settles(() => [presses(), depth()], [[], 0]);
    }),
);
