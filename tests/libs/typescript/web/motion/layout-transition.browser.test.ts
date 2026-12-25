import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { DisclosureCases } from '#/disclosure.cases';
import { LayoutTransitionCases } from '#/layout-transition.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const QUARTER = { time: 0.26875, value: 0.15625 };

const clipped = (element: Element) => {
    const { clipPath } = getComputedStyle(element);
    const [top = 0, right = top, bottom = top] = clipPath.startsWith('inset(')
        ? clipPath
              .slice('inset('.length)
              .split(' ')
              .map((cut) => Math.max(0, Number.parseFloat(cut)))
        : [];
    return { right, bottom };
};

const open = Effect.fnUntraced(function* (state: (typeof LayoutTransitionCases)[keyof typeof LayoutTransitionCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const list = page.getByRole('list').element();
    const box = (element: Element) => {
        const corner = list.getBoundingClientRect();
        const { left, top, width, height } = element.getBoundingClientRect();
        const cut = clipped(element);
        return [left - corner.left, top - corner.top, width - cut.right, height - cut.bottom].map(Math.round);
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
        yield* moves.seek({ progress: QUARTER.time });
        const reached = box(tile('Plan'))[0] ?? 0;
        yield* press('Reverse');
        const turned = box(tile('Plan'))[0] ?? 0;

        assert.strictEqual(reached, Math.round(360 * QUARTER.value));
        assert.approximately(turned, reached, 1);
    }),
);

it.effect(
    'moves the marker of the chosen tile on while a copy of that tile stands in the top layer, also in a list that is a popover',
    Effect.fnUntraced(function* () {
        const { box, list, tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        const copy = Object.assign(document.createElement('li'), { popover: 'manual', innerHTML: tile('Plan').innerHTML });
        copy.style.cssText = 'position:fixed;inset:300px auto auto 20px;margin:0';
        list.setAttribute('popover', 'manual');
        Object.assign(list.style, { inset: '100px auto auto 0', border: '0' });
        list.append(copy);
        copy.parentElement?.showPopover();
        copy.showPopover();
        yield* press('Detail');
        yield* moves.seek({ elapsed: 0 });

        assert.deepStrictEqual(box(tile('Detail').querySelector('[role="img"]') ?? list), [0, 56, 100, 4]);
        assert.deepStrictEqual(copy.getAnimations({ subtree: true }), []);
    }),
);

it.effect(
    'moves the marker from the tile that stays while a tile that leaves still draws one of its own',
    Effect.fnUntraced(function* () {
        const { box, list, tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        const copy = Object.assign(document.createElement('li'), { innerHTML: tile('Plan').innerHTML });
        copy.toggleAttribute('data-ending-style', true);
        list.append(copy);
        yield* press('Detail');
        yield* moves.seek({ elapsed: 0 });

        assert.deepStrictEqual(box(tile('Detail').querySelector('[role="img"]') ?? list), [0, 56, 100, 4]);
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
    { size: 'surface', state: LayoutTransitionCases.surface, shrinks: [200, 120] },
    { size: 'clip', state: LayoutTransitionCases.clip, shrinks: [100, 60] },
] as const)(
    'grows and shrinks a tile without covering its neighbor, by $size, and lets its content keep its shape',
    Effect.fnUntraced(function* ({ state, shrinks: [width, height] }) {
        const { box, tile, moves } = yield* open(state, 'system');
        const both = () => [box(tile('Plan')), box(tile('Section'))];
        const word = page.getByRole('button', { name: 'Plan', exact: true }).element();
        const { width: length } = word.getBoundingClientRect();
        yield* press('Grow the plan');
        yield* moves.seek({ elapsed: 0 });
        assert.deepStrictEqual(both(), [
            [0, 0, 100, 60],
            [120, 0, 100, 60],
        ]);
        assert.approximately(word.getBoundingClientRect().width, length, 0.5);
        yield* moves.finish;
        assert.deepStrictEqual(both(), [
            [0, 0, 200, 120],
            [220, 0, 100, 60],
        ]);
        yield* press('Grow the plan');
        yield* moves.seek({ elapsed: 0 });

        assert.deepStrictEqual(both(), [
            [0, 0, width, height],
            [220, 0, 100, 60],
        ]);
    }),
);

it.effect(
    'gives a tile that comes back halfway its own place and size again',
    Effect.fnUntraced(function* () {
        const { box, tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        yield* press('Remove the first');
        yield* moves.seek({ progress: 0.5 });
        yield* press('Bring all back');
        yield* moves.finish;

        assert.deepStrictEqual(
            ['Plan', 'Section'].map((name) => box(tile(name))),
            [
                [0, 0, 100, 60],
                [120, 0, 100, 60],
            ],
        );
    }),
);

it.effect(
    'leaves what another component pinned and placed inside it alone',
    Effect.fnUntraced(function* () {
        const { tile, moves } = yield* open(LayoutTransitionCases.reorder, 'system');
        const tooltip = yield* attachElement('div');
        tooltip.dataset['pinned'] = '';
        tooltip.style.setProperty('position', 'absolute');
        tile('Plan').append(tooltip);
        yield* press('Reverse');
        yield* moves.finish;

        assert.isTrue(tooltip.matches('[data-pinned]'));
        assert.strictEqual(tooltip.style.position, 'absolute');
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

it.effect(
    'puts tiles in their new places at once while the list is busy, and lets them travel once it is not',
    Effect.fnUntraced(function* () {
        const { list, box, tile, moves } = yield* open(LayoutTransitionCases.idle, 'system');
        list.setAttribute('aria-busy', 'true');
        yield* press('Reverse');
        const [busy] = box(tile('Plan'));
        list.setAttribute('aria-busy', 'false');
        yield* press('Reverse');
        yield* moves.seek({ elapsed: 0 });
        const [idle] = box(tile('Plan'));
        yield* moves.finish;

        assert.deepStrictEqual([busy, idle, box(tile('Plan'))[0]], [360, 360, 0]);
    }),
);

// --- [COLLAPSE]

const disclose = Effect.fnUntraced(function* (policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(DisclosureCases.collapse, container);
    const panel = () => container.querySelector('[role="region"]');
    const edges = () => {
        const element = panel() ?? container;
        const { top, bottom } = element.getBoundingClientRect();
        return { shown: bottom - clipped(element).bottom - top, below: page.getByRole('note').element().getBoundingClientRect().top - top };
    };
    const follows = (share: number) => {
        const { shown, below } = edges();
        assert.approximately(shown, below, 0.5);
        assert.approximately(shown, share, 0.5);
    };
    const running = Effect.promise(() => vi.waitUntil(() => (panel()?.getAnimations().length ?? 0) > 0));
    return { container, panel, follows, running, moves: animationsOf(container) };
});

it.effect(
    'closes a panel by its clip as the text below glides over it, then drops it',
    Effect.fnUntraced(function* () {
        const { panel, follows, running, moves } = yield* disclose('system');
        yield* press('Structure');
        yield* running;
        yield* moves.seek({ progress: 0 });
        follows(120);
        yield* moves.seek({ progress: 0.5 });
        follows(60);
        assert.deepStrictEqual(page.getByRole('button', { name: 'Structure' }).element().getAnimations(), []);
        yield* moves.finish;

        yield* Effect.promise(() => expect.poll(panel).toBe(null));
    }),
);

it.effect(
    'carries the clip and the text below on together, on one edge, as a panel turns back halfway',
    Effect.fnUntraced(function* () {
        const { container, panel, follows, running, moves } = yield* disclose('system');
        yield* press('Structure');
        yield* running;
        yield* moves.finish;
        yield* Effect.promise(() => expect.poll(panel).toBe(null));
        yield* press('Structure');
        yield* running;
        yield* moves.seek({ progress: 0.5 });
        follows(60);
        yield* press('Structure');
        yield* Effect.promise(() => expect.poll(() => panel()?.matches('[data-layout-pinned]')).toBe(true));
        follows(60);
        container.getAnimations({ subtree: true }).forEach((animation) => {
            const time = Number(animation.currentTime) < 150_000 ? QUARTER.time : 1 - QUARTER.time;
            Object.assign(animation, { currentTime: 600_000 * time });
        });

        follows(120 * (1 - 2 * QUARTER.value));
    }),
);

it.effect(
    'closes a panel at once in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { panel } = yield* disclose('reduced');
        yield* press('Structure');

        yield* Effect.promise(() => expect.poll(panel).toBe(null));
    }),
);
