import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { MarqueeCases } from '#/marquee.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof MarqueeCases)[keyof typeof MarqueeCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const band = page.getByRole('region', { name: 'Band' }).element();
    yield* Effect.promise(() => userEvent.unhover(band));
    const strips = () => [...band.querySelectorAll('[data-strip]')];
    return {
        band,
        moves: animationsOf(band),
        strips,
        counts: (count: number) => Effect.promise(() => vi.waitUntil(() => strips().length === count)),
        runs: Effect.promise(() => vi.waitUntil(() => band.getAnimations({ subtree: true }).length > 0)),
        places: () => strips().map((strip) => Math.round(strip.getBoundingClientRect().left - band.getBoundingClientRect().left) + 0),
        states: () => band.getAnimations({ subtree: true }).map(({ playState }) => playState),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'fills its frame with copies, and ends each cycle where it began',
    Effect.fnUntraced(function* () {
        const { moves, counts, places } = yield* open(MarqueeCases.wrap, 'system');
        yield* counts(5);
        const seen = yield* Effect.forEach([0, 0.5, 0.9999], (progress) => Effect.map(moves.seek({ progress }), places));

        assert.deepStrictEqual(seen, [
            [0, 120, 240, 360, 480],
            [-60, 60, 180, 300, 420],
            [-120, 0, 120, 240, 360],
        ]);
    }),
);

it.effect(
    'runs the other way in text that reads from the right',
    Effect.fnUntraced(function* () {
        const { moves, counts, places } = yield* open(MarqueeCases.rightToLeft, 'system');
        yield* counts(5);
        yield* moves.seek({ progress: 0.5 });

        assert.deepStrictEqual(places(), [360, 240, 120, 0, -120]);
    }),
);

it.effect(
    'rests at each end of content it runs through and back',
    Effect.fnUntraced(function* () {
        const { moves, runs, places } = yield* open(MarqueeCases.bounce, 'system');
        yield* runs;
        const seen = yield* Effect.forEach(['0 seconds', '1 second', '1500 millis', '2 seconds', '3 seconds', '3500 millis', '3999 millis'] as const, (elapsed) => Effect.map(moves.seek({ elapsed }), places));

        assert.deepStrictEqual(seen, [[0], [0], [-50], [-100], [-100], [-50], [0]]);
    }),
);

it.effect(
    'moves cut-off text while the pointer is on it',
    Effect.fnUntraced(function* () {
        const cut = yield* open(MarqueeCases.cutOff, 'system');
        yield* cut.counts(2);
        assert.deepStrictEqual(cut.states(), []);
        yield* Effect.promise(() => userEvent.hover(page.getByRole('region', { name: 'Band' })));

        yield* Effect.promise(() => expect.poll(cut.states).toStrictEqual(['running']));
    }),
);

it.effect(
    'leaves text that fits its frame alone',
    Effect.fnUntraced(function* () {
        const { counts, states } = yield* open(MarqueeCases.fitting, 'system');
        yield* counts(1);

        assert.deepStrictEqual(states(), []);
    }),
);

it.effect(
    'stands still in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { counts, states, places } = yield* open(MarqueeCases.wrap, 'reduced');
        yield* counts(5);

        assert.notInclude(states(), 'running');
        assert.strictEqual(places()[0], 0);
    }),
);

it.effect(
    'keeps its copies one step apart as its frame grows under way',
    Effect.fnUntraced(function* () {
        const { band, moves, counts, places } = yield* open(MarqueeCases.wrap, 'system');
        yield* counts(5);
        yield* moves.seek({ progress: 0.4 });
        band.style.setProperty('inline-size', '700px');
        yield* counts(7);

        assert.deepStrictEqual(places(), [-48, 72, 192, 312, 432, 552, 672]);
    }),
);

it.effect(
    'goes on from where it is at another speed',
    Effect.fnUntraced(function* () {
        const { moves, runs, places } = yield* open(MarqueeCases.wrap, 'system');
        yield* runs;
        yield* moves.seek({ progress: 0.4 });
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Slow down' })));
        yield* Effect.promise(() => vi.waitUntil(() => page.getByRole('button', { name: 'Speed up' }).query() !== null));

        assert.strictEqual(places()[0], -48);
    }),
);

it.effect.each([
    { reason: 'its region reduces motion', state: MarqueeCases.cutOff, policy: 'reduced' },
    { reason: 'nobody points at it', state: MarqueeCases.cutOff, policy: 'system' },
])(
    'lets a reader scroll to the end of cut-off text while $reason',
    Effect.fnUntraced(function* ({ state, policy }) {
        const { band, strips } = yield* open(state, policy);
        const scroller = [band, ...band.querySelectorAll('*')].find((node) => node.scrollWidth > node.clientWidth && getComputedStyle(node).overflowX === 'auto');
        scroller?.scrollTo({ left: 1000, behavior: 'instant' });

        assert.approximately(strips()[0]?.getBoundingClientRect().right ?? 0, band.getBoundingClientRect().right, 1);
    }),
);

it.effect(
    'answers a press on any copy of an item',
    Effect.fnUntraced(function* () {
        const { band, moves, counts } = yield* open(MarqueeCases.linked, 'system');
        yield* counts(3);
        yield* moves.seek({ progress: 0.9 });
        const frame = band.getBoundingClientRect();
        const shown = [...band.querySelectorAll('a')].find((link) => link.getBoundingClientRect().left > frame.left && link.getBoundingClientRect().right < frame.right);
        assert(shown !== undefined);
        const { left, top, width, height } = shown.getBoundingClientRect();
        assert.isNotNull(shown.closest('[aria-hidden]'));
        yield* Effect.promise(() => userEvent.pointer([{ coords: { x: left + width / 2, y: top + height / 2 } }, { keys: '[MouseLeft]' }]));

        yield* Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent('1'));
        assert.notStrictEqual(document.activeElement, shown);
    }),
);

it.effect(
    'brings an item that takes the focus as near the middle as its strip reaches, and offers each item once to the keyboard',
    Effect.fnUntraced(function* () {
        const { band, moves, counts } = yield* open(MarqueeCases.linked, 'system');
        yield* counts(3);
        const link = band.querySelector('a');
        assert(link !== null);
        const middle = (node: Element) => {
            const { left, width } = node.getBoundingClientRect();
            return left + width / 2;
        };
        yield* moves.seek({ progress: 0 });
        const rest = middle(link);
        yield* moves.seek({ progress: 0.95 });
        yield* Effect.promise(() => userEvent.keyboard('{Tab}'));
        assert.strictEqual(document.activeElement, link);
        assert.approximately(middle(link), Math.min(rest, middle(band)), 1);
        yield* Effect.promise(() => userEvent.keyboard('{Tab}'));

        assert.strictEqual(document.activeElement?.textContent, 'Slow down');
    }),
);
