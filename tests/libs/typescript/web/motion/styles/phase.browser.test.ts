import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Array, Effect, Number } from 'effect';
import { page } from 'vitest/browser';
import { PhaseCases } from '#/styles/phase.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof PhaseCases)[keyof typeof PhaseCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const { container, keyboard, pointer, coordsIn } = yield* openCase(state);
    container.dataset['motion'] = policy;
    const chip = page.getByRole('button');
    const number = (element: Element, name: string) => Number.round(globalThis.Number(getComputedStyle(element).getPropertyValue(name)), 2);
    return {
        keyboard,
        over: pointer(coordsIn(chip)(100, 30)),
        away: pointer({ coords: { x: 2, y: 2 } }),
        down: pointer({ ...coordsIn(chip)(100, 30), keys: '[MouseLeft>]' }),
        up: pointer({ keys: '[/MouseLeft]' }),
        moves: animationsOf(chip.element()),
        phase: () => number(chip.element(), '--phase'),
        slices: () => Array.fromIterable(chip.element().querySelectorAll('[data-part]')).map((part) => number(part, '--staggered-phase')),
    };
});

const settles = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 5000 }).toStrictEqual(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'rises under the pointer and falls once it leaves',
    Effect.fnUntraced(function* () {
        const { over, away, phase } = yield* open(PhaseCases.hover, 'system');
        assert.strictEqual(phase(), 0);
        yield* over;
        yield* settles(phase, 1);
        yield* away;
        yield* settles(phase, 0);
    }),
);

it.effect(
    'rises for focus by key and falls once it moves on',
    Effect.fnUntraced(function* () {
        const { keyboard, phase } = yield* open(PhaseCases.focus, 'system');
        yield* keyboard('{Tab}');
        yield* settles(phase, 1);
        yield* keyboard('{Shift>}{Tab}{/Shift}');
        yield* settles(phase, 0);
    }),
);

it.effect(
    'rises while it is held down',
    Effect.fnUntraced(function* () {
        const { over, down, up, phase } = yield* open(PhaseCases.press, 'system');
        yield* over;
        yield* settles(phase, 0);
        yield* down;
        yield* settles(phase, 1);
        yield* up;
        yield* settles(phase, 0);
    }),
);

it.effect.each([{ state: PhaseCases.open }, { state: PhaseCases.selected }])(
    'stands at its end where the state holds from the start, $#',
    Effect.fnUntraced(function* ({ state }) {
        const { phase, slices } = yield* open(state, 'system');

        assert.deepStrictEqual([phase(), slices()], [1, [1, 1, 1]]);
    }),
);

it.effect(
    'turns a stagger back from halfway with every part where it was',
    Effect.fnUntraced(function* () {
        const { over, away, moves, phase, slices } = yield* open(PhaseCases.slow, 'system');
        yield* over;
        yield* moves.seek({ progress: 0.5 });
        assert.deepStrictEqual([phase(), slices()], [0.5, [1, 0.5, 0]]);
        yield* away;
        yield* moves.seek({ progress: 0 });
        assert.deepStrictEqual([phase(), slices()], [0.5, [1, 0.5, 0]]);
        yield* moves.seek({ progress: 0.5 });

        assert.deepStrictEqual([phase(), slices()], [0.25, [0.5, 0, 0]]);
    }),
);

it.effect(
    'staggers its parts in the order the set states',
    Effect.fnUntraced(function* () {
        const { over, moves, slices } = yield* open(PhaseCases.reversed, 'system');
        yield* over;
        yield* moves.seek({ progress: 0.5 });

        assert.deepStrictEqual(slices(), [0, 0.5, 1]);
    }),
);

it.effect(
    'shows a state at once in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { over, away, phase } = yield* open(PhaseCases.slow, 'reduced');
        yield* over;
        yield* settles(phase, 1);
        yield* away;
        yield* settles(phase, 0);
    }),
);

it.effect(
    'keeps the time of a press a hand holds where motion is reduced, and drops it once the hand lets go',
    Effect.fnUntraced(function* () {
        const { down, up, moves, phase } = yield* open(PhaseCases.held, 'reduced');
        yield* down;
        yield* moves.seek({ progress: 0.25 });
        assert.strictEqual(phase(), 0.25);
        yield* up;
        yield* settles(phase, 0);
    }),
);
