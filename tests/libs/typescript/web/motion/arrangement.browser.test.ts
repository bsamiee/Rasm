import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Number } from 'effect';
import { page } from 'vitest/browser';
import { ArrangementCases } from '#/arrangement.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof ArrangementCases)[keyof typeof ArrangementCases], direction: string) {
    const { container } = yield* openCase(state);
    container.dir = direction;
    const deck = page.getByRole('group', { name: 'Deck' }).element();
    const cards = Array.fromIterable(deck.querySelectorAll('[role=img]'));
    const places = () => {
        const middle = deck.getBoundingClientRect();
        return cards.map((card) => {
            const { left, top, width, height } = card.getBoundingClientRect();
            return [left + width / 2 - middle.left - middle.width / 2, top + height / 2 - middle.top - middle.height / 2, width, height].map((side) => Number.round(side, 1) + 0);
        });
    };
    return { deck, cards, places };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { arrangement: 'a row a fraction past its second card', state: ArrangementCases.row, places: [-150, -30, 90, 210].map((x) => [x, 0, 100, 60]) },
    { arrangement: 'an endless set the short way round', state: ArrangementCases.endless, places: [-125, -25, 75, 175, 275, -225].map((x) => [x, 0, 100, 60]) },
    { arrangement: 'the sides of a cube edge on', state: ArrangementCases.cube, places: [-50, 0, 50].map((x) => [x, 0, x === 0 ? 100 : 0, 60]) },
    {
        arrangement: 'a wheel whose cards stay upright',
        state: ArrangementCases.wheel,
        places: [
            [-100, 100],
            [0, 0],
            [100, 100],
        ].map((at) => [...at, 100, 60]),
    },
    { arrangement: 'a stack whose front card alone is lifted', state: ArrangementCases.lifted, places: [-22, 10, 20, 30].map((y) => [0, y, 100, 60]) },
    {
        arrangement: 'a pile that shrinks within two places behind',
        state: ArrangementCases.pile,
        places: [
            [0, -20, 50, 30],
            [0, -10, 75, 45],
            [0, 0, 100, 60],
            [0, 40, 100, 60],
            [0, 80, 100, 60],
        ],
    },
    { arrangement: 'cards that stop turning after one place and moving after two', state: ArrangementCases.limited, places: [-100, -100, -50, 0, 50, 100, 100].map((x) => (x === 0 ? [0, 0, 100, 60] : [x, 0, 60, 100])) },
    { arrangement: 'cards in seats of their own', state: ArrangementCases.seated, places: [-40, 0, 40].map((x) => [x, 0, 100, 60]) },
])(
    'draws $arrangement',
    Effect.fnUntraced(function* ({ state, places: expected }) {
        const { places } = yield* open(state, 'ltr');

        assert.deepStrictEqual(places(), expected);
    }),
);

it.effect(
    'draws the same picture a lap later, and its mirror from right to left',
    Effect.fnUntraced(function* () {
        const { deck, places } = yield* open(ArrangementCases.endless, 'rtl');
        const drawn = places();
        deck.setAttribute('style', `${deck.getAttribute('style')}; --arrangement-position: -10.75; transition: none`);

        assert.deepStrictEqual(places(), drawn);
        assert.deepStrictEqual(
            drawn.map(([x]) => x),
            [125, 25, -75, -175, -275, 225],
        );
    }),
);

it.effect(
    'fades to its limit within its reach and puts the nearest card on top',
    Effect.fnUntraced(function* () {
        const { cards } = yield* open(ArrangementCases.limited, 'ltr');

        assert.deepStrictEqual(
            cards.map((card) => Number.round(globalThis.Number(getComputedStyle(card).opacity), 2)),
            [0.2, 0.2, 0.6, 1, 0.6, 0.2, 0.2],
        );
        assert.deepStrictEqual(
            cards.map((card) => globalThis.Number(getComputedStyle(card).zIndex) + 0),
            [-3, -2, -1, 0, -1, -2, -3],
        );
    }),
);

it.effect(
    'passes from one arrangement to another by a number',
    Effect.fnUntraced(function* () {
        const { deck, places } = yield* open(ArrangementCases.seated, 'ltr');
        const xy = () => places().map(([x, y]) => [x, y]);
        deck.setAttribute('style', `${deck.getAttribute('style')}; --phase: 0.25`);

        assert.deepStrictEqual(xy(), [
            [-30, -35],
            [0, -10],
            [30, 15],
        ]);
    }),
);

it.effect(
    'reads its places from a scroller of the browser',
    Effect.fnUntraced(function* () {
        const frame = yield* attachElement('div', { innerHTML: Array.makeBy(5, () => '<div style="flex: none; inline-size: 200px; block-size: 50px"></div>').join('') });
        frame.setAttribute('style', 'display: flex; inline-size: 200px; overflow: auto; --arrangement-range: 1');
        frame.dataset['arrangement'] = 'scroll';
        const offsets = () =>
            Array.fromIterable(frame.children)
                .slice(0, 2)
                .map((item) => Number.round(globalThis.Number(getComputedStyle(item).getPropertyValue('--arrangement-offset')), 2) + 0);
        yield* Effect.promise(() => expect.poll(offsets).toStrictEqual([0, 1]));
        frame.scrollLeft = 50;
        yield* Effect.promise(() => expect.poll(offsets).toStrictEqual([-0.25, 0.75]));
    }),
);
