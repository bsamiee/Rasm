import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { WheelCases } from '#/scroll/wheel.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const sheets = page.getByRole('region', { name: 'Sheets' });

const notes = page.getByTestId('notes');

const turn = (over: typeof sheets, ...deltas: readonly Pick<WheelEventInit, 'deltaX' | 'deltaY' | 'deltaMode'>[]) => deltas.map((delta) => !over.element().dispatchEvent(new WheelEvent('wheel', { ...delta, bubbles: true, cancelable: true })));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'counts whole steps, keeps what is left over, and drops it where the hand turns back',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(WheelCases.sheets);
        assert.deepStrictEqual(turn(sheets, { deltaY: 30 }, { deltaY: 30 }, { deltaY: -30 }, { deltaY: -15 }), [true, true, true, true]);
        yield* expectStatus('Reports', 'block 30 (0) | block 60 (1) | block 30 (0) | block 15 (-1) | block ended 15');
    }),
);

it.live(
    'takes a line of its text for a step, and a notch of a wheel for one however far the system scrolls by it',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(WheelCases.lines);
        turn(sheets, { deltaY: 3, deltaMode: WheelEvent.DOM_DELTA_LINE }, { deltaY: 45 });
        yield* expectStatus('Reports', 'block 60 (1) | block 105 (2) | block ended 105');
    }),
);

it.live.each([
    { state: 'sheets' as const, read: 'inline 80 (2) | inline ended 80' },
    { state: 'mirrored' as const, read: 'inline -80 (-2) | inline ended -80' },
])('moves towards the end of a line or back from it in $state', ({ state, read }) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(WheelCases[state]);
        turn(sheets, { deltaX: 80 });
        yield* expectStatus('Reports', read);
    }),
);

it.live(
    'leaves a turn to the notes it began over, up to the pause after it',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(WheelCases.sheets);
        const element = notes.element();
        assert.deepStrictEqual(turn(notes, { deltaY: 30 }), [false]);
        element.scrollTop = element.scrollHeight;
        assert.deepStrictEqual(turn(notes, { deltaY: 30 }), [false]);
        yield* Effect.promise(() => expect.poll(() => turn(notes, { deltaY: 40 }), { interval: 150 }).toEqual([true]));
        yield* expectStatus('Reports', 'block 40 (1) | block ended 40');
    }),
);

it.live(
    'leaves the way that is closed to the page, and every way without focus where it asks for it',
    Effect.fnUntraced(function* () {
        yield* Effect.scoped(
            Effect.gen(function* () {
                const { expectStatus } = yield* openCase(WheelCases.last);
                yield* Effect.promise(() => userEvent.wheel(sheets, { delta: { y: 120 } }));
                yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(0));
                yield* expectStatus('Reports', '');
            }),
        );
        const { expectStatus } = yield* openCase(WheelCases.focused);
        assert.deepStrictEqual(turn(sheets, { deltaY: 40 }), [false]);
        notes.element().focus();
        yield* Effect.promise(() => expect.poll(() => turn(sheets, { deltaY: 40 }), { interval: 150 }).toEqual([true]));
        yield* expectStatus('Reports', 'block 40 (1) | block ended 40');
    }),
);
