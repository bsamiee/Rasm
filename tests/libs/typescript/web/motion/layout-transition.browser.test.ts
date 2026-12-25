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
import { LayoutTransitionCases } from '#/layout-transition.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof LayoutTransitionCases)[keyof typeof LayoutTransitionCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const list = page.getByRole('list').element();
    const box = (element: Element) => {
        const corner = list.getBoundingClientRect();
        const { left, top, width, height } = element.getBoundingClientRect();
        return [left - corner.left, top - corner.top, width, height].map(Math.round);
    };
    return { list, box, tile: (name: string) => page.getByRole('listitem', { includeHidden: true }).filter({ hasText: name }).element(), moves: animationsOf(list) };
});

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'draws moved tiles where they stood, and lets them travel to their new places',
    Effect.fnUntraced(function* () {
        const { box, tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        yield* press('Reverse');
        yield* moves.seek({ elapsed: 0 });
        const before = ['Plan', 'Section', 'Elevation', 'Detail'].map((name) => box(tile(name))[0]);
        yield* moves.finish;

        assert.deepStrictEqual(before, [0, 120, 240, 360]);
        assert.deepStrictEqual(
            ['Plan', 'Section', 'Elevation', 'Detail'].map((name) => box(tile(name))[0]),
            [360, 240, 120, 0],
        );
    }),
);

it.effect(
    'goes on from where a tile is when its place changes again on the way',
    Effect.fnUntraced(function* () {
        const { box, tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        yield* press('Reverse');
        yield* moves.seek({ progress: 0.25 });
        const reached = box(tile('Plan'))[0] ?? 0;
        yield* press('Reverse');
        const turned = box(tile('Plan'))[0] ?? 0;

        assert.isTrue(reached > 20 && reached < 340);
        assert.approximately(turned, reached, 1);
    }),
);

it.effect(
    'holds a leaving tile where it stood while the others close the gap',
    Effect.fnUntraced(function* () {
        const { list, box, tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        const leaving = tile('Plan');
        yield* press('Remove the first');
        yield* moves.seek({ elapsed: 0 });
        assert.deepStrictEqual(
            [box(leaving), box(tile('Section'))],
            [
                [0, 0, 100, 60],
                [120, 0, 100, 60],
            ],
        );
        yield* moves.finish;

        yield* Effect.promise(() => expect.poll(() => list.children.length).toBe(3));
        assert.deepStrictEqual(box(tile('Section')), [0, 0, 100, 60]);
    }),
);

it.effect(
    'moves the marker of the chosen tile from the old choice to the new one, also while both move',
    Effect.fnUntraced(function* () {
        const { box, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        const marker = () => page.getByRole('img', { name: 'Chosen' }).element();
        yield* press('Detail');
        yield* moves.seek({ elapsed: 0 });
        assert.deepStrictEqual(box(marker()), [0, 56, 100, 4]);
        yield* moves.finish;
        assert.deepStrictEqual(box(marker()), [360, 56, 100, 4]);
        yield* press('Reverse');
        yield* moves.seek({ elapsed: 0 });

        assert.deepStrictEqual(box(marker()), [360, 56, 100, 4]);
    }),
);

it.effect.each([
    { size: 'scale', state: LayoutTransitionCases.scale },
    { size: 'reflow', state: LayoutTransitionCases.reflow },
] as const)(
    'grows a tile from its old size without covering its neighbor, by $size',
    Effect.fnUntraced(function* ({ state }) {
        const { box, tile, moves } = yield* open(state, 'system');
        yield* press('Grow the plan');
        yield* moves.seek({ elapsed: 0 });
        assert.deepStrictEqual(
            [box(tile('Plan')), box(tile('Section'))],
            [
                [0, 0, 100, 60],
                [120, 0, 100, 60],
            ],
        );
        yield* moves.finish;

        assert.deepStrictEqual(
            [box(tile('Plan')), box(tile('Section'))],
            [
                [0, 0, 200, 120],
                [220, 0, 100, 60],
            ],
        );
    }),
);

it.effect(
    'puts tiles in their new places at once in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { list, box, tile } = yield* open(LayoutTransitionCases.reorder, 'reduced');
        yield* press('Reverse');

        assert.deepStrictEqual(list.getAnimations({ subtree: true }), []);
        assert.strictEqual(box(tile('Plan'))[0], 360);
    }),
);
