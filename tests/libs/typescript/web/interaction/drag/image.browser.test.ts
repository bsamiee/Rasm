import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { openCase } from '@rasm/testing/web/open-case';
import { DragImage } from '@rasm/web-interaction/drag/image';
import { Array, Effect, Number } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { DragImageCases } from '#/drag/image.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const hosts = () => [...document.querySelectorAll<HTMLElement>(`[${DragImage.image}]`)];

const cardOf = (id: string) => document.querySelector<HTMLElement>(`[data-drag-card="${id}"]`);

const boxes = (root: Element | null | undefined) => (root instanceof Element ? [root, ...root.querySelectorAll('*')] : []).map((element) => element.getBoundingClientRect()).map(({ x, y, width, height }) => ({ x, y, width, height }));

const away = (one: ReturnType<typeof boxes>, other: ReturnType<typeof boxes>, x = 0, y = 0) =>
    one.length === other.length ? Number.ReducerMax.combineAll(Array.zip(one, other).flatMap(([from, to]) => [from.x + x - to.x, from.y + y - to.y, from.width - to.width, from.height - to.height].map(Math.abs))) : Infinity;

const travel = Effect.acquireRelease(
    Effect.sync(() => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(`[${DragImage.image}='travelling'] { transition: translate 10s linear } [${DragImage.image}='leaving'] { opacity: 0; transition: opacity 10s linear }`);
        document.adoptedStyleSheets.push(sheet);
        return sheet;
    }),
    (sheet) =>
        Effect.sync(() => {
            document.adoptedStyleSheets = document.adoptedStyleSheets.filter((held) => held !== sheet);
        }),
);

const settles = (holds: () => boolean) => Effect.promise(() => expect.poll(holds).toBe(true));

const stands = (distance: () => number) => Effect.promise(() => expect.poll(distance).toBeLessThan(0.6));

const hand = Effect.fnUntraced(function* (id: string, { point }: { readonly point: (...actions: readonly { readonly coords?: { readonly x: number; readonly y: number }; readonly keys?: string }[]) => Effect.Effect<void> }) {
    yield* settles(() => document.querySelector<HTMLElement>('[style*="touch-action"]') !== null);
    const [start] = boxes(cardOf(id));
    const at = { x: (start?.x ?? 0) + (start?.width ?? 0) / 4, y: (start?.y ?? 0) + (start?.height ?? 0) / 3 };
    const to = (x: number, y: number) => ({ coords: { x: at.x + x, y: at.y + y } });
    yield* Effect.acquireRelease(point({ ...to(0, 0), keys: '[MouseLeft>]' }), () => point({ keys: '[/MouseLeft]' }));
    return { at, to, point };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(['flat', 'turned', 'zoomed', 'table', 'grid'] as const)(
    'draws a card as it stands under the hand, above the list that clips it: %s',
    Effect.fnUntraced(function* (state) {
        const { to, point, at } = yield* hand('Section', yield* openCase(DragImageCases[state]));
        const stood = boxes(cardOf('Section'));
        yield* point(to(150, 170), to(330, 190));
        yield* stands(() => away(stood, boxes(hosts()[0]?.firstElementChild), 330, 190));
        const [host] = hosts();
        assert.isBelow(away(stood, boxes(cardOf('Section'))), 0.01);
        const { scrollWidth, clientWidth } = cardOf('Section')?.closest('[data-drag-list]') ?? document.body;
        assert.strictEqual(scrollWidth, clientWidth);
        Object.assign(host ?? {}, { inert: false });
        host?.style.setProperty('pointer-events', 'auto');
        assert.isTrue(host?.contains(document.elementFromPoint(at.x + 330, at.y + 190)));
        yield* point({ keys: '[/MouseLeft]' });
        yield* settles(() => hosts().length === 0);
    }),
);

it.live(
    'holds a picture of its own by the same share as the card',
    Effect.fnUntraced(function* () {
        const { to, point, at } = yield* hand('Section', yield* openCase(DragImageCases.chip));
        yield* point(to(100, 60), to(120, 80));
        const held = () => boxes(hosts()[0]?.firstElementChild).map(({ x, y, width, height }) => Math.hypot(x + width / 4 - at.x - 120, y + height / 3 - at.y - 80))[0] ?? Infinity;
        yield* stands(held);
        assert.closeTo(hosts()[0]?.firstElementChild?.getBoundingClientRect().width ?? 0, 0.7 * (50 * Math.cos(Math.PI / 22.5) + 20 * Math.sin(Math.PI / 22.5)), 0.5);
        yield* point({ keys: '[/MouseLeft]' });
    }),
);

it.live.each([
    { state: 'asks', answer: 'Move it', list: 'Review' },
    { state: 'asks', answer: 'Leave it', list: 'Draft' },
    { state: 'asksLate', answer: 'Move it', list: 'Review' },
] as const)(
    'waits in the air for an answer, then lands in $list on "$answer", in $state',
    Effect.fnUntraced(function* ({ state, answer, list }) {
        yield* travel;
        const { to, point } = yield* hand('Section', yield* openCase(DragImageCases[state]));
        const stood = boxes(cardOf('Section'));
        const inAir = () => away(stood, boxes(hosts()[0]?.firstElementChild), 250, 40);
        yield* point(to(150, 20), to(250, 40), { keys: '[/MouseLeft]' });
        yield* stands(inAir);
        yield* Effect.promise(() => document.body.animate([], 400).finished);
        yield* stands(inAir);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: answer })));
        yield* settles(() => (hosts()[0]?.getAnimations().length ?? 0) > 0);
        const [host] = hosts();
        const card = cardOf('Section');
        assert.strictEqual(card?.closest('[data-drag-list]')?.ariaLabel, list);
        assert.strictEqual(getComputedStyle(card ?? document.body).opacity, '0');
        yield* animationsOf(host ?? document.body).seek({ progress: 0 });
        assert.isBelow(inAir(), 0.6);
        const flight = yield* animationsOf(host ?? document.body).seek({ progress: 1 });
        assert.isBelow(away(boxes(card), boxes(host?.firstElementChild)), 0.6);
        flight.forEach((animation) => {
            animation.finish();
        });
        yield* settles(() => hosts().length === 0);
        assert.strictEqual(getComputedStyle(card ?? document.body).opacity, '1');
    }),
);

it.live(
    'lands each picture of a selection on its own card, past one that is folded away',
    Effect.fnUntraced(function* () {
        yield* travel;
        const { to, point } = yield* hand('Section', yield* openCase(DragImageCases.several));
        yield* point(to(150, 20), to(250, 40), { keys: '[/MouseLeft]' });
        yield* settles(() => hosts().length === 2 && hosts().every((host) => host.getAnimations().length > 0));
        const flights = yield* Effect.forEach(hosts(), (host) => animationsOf(host).seek({ progress: 1 }));
        const landed = (id: string) => hosts().filter((host) => away(boxes(cardOf(id)), boxes(host.firstElementChild)) < 0.6).length;
        assert.deepStrictEqual(['Section', 'Schedule'].map(landed), [1, 1]);
        flights.flat().forEach((animation) => {
            animation.finish();
        });
        yield* settles(() => hosts().length === 0);
    }),
);

it.live(
    'lands on its card also when the list scrolls on the way',
    Effect.fnUntraced(function* () {
        yield* travel;
        const { to, point } = yield* hand('Section', yield* openCase(DragImageCases.flat));
        yield* point(to(10, 10), to(20, 12), { keys: '[/MouseLeft]' });
        yield* settles(() => (hosts()[0]?.getAnimations().length ?? 0) > 0);
        cardOf('Section')?.closest('[data-drag-list]')?.scrollBy(0, 60);
        yield* Effect.promise(() => document.body.animate([], 100).finished);
        const flight = yield* animationsOf(hosts()[0] ?? document.body).seek({ progress: 1 });
        assert.isBelow(away(boxes(cardOf('Section')), boxes(hosts()[0]?.firstElementChild)), 0.6);
        flight.forEach((animation) => {
            animation.finish();
        });
        yield* settles(() => hosts().length === 0);
    }),
);

it.live(
    'is caught where it flies, and fades where nothing is left to land on',
    Effect.fnUntraced(function* () {
        yield* travel;
        const opened = yield* openCase(DragImageCases.flat);
        const first = yield* hand('Section', opened);
        yield* first.point(first.to(150, 20), first.to(250, 40), { keys: '[/MouseLeft]' });
        yield* settles(() => (hosts()[0]?.getAnimations().length ?? 0) > 0);
        yield* animationsOf(hosts()[0] ?? document.body).seek({ progress: 0.5 });
        const flying = boxes(hosts()[0]?.firstElementChild);
        const again = yield* hand('Section', opened);
        yield* again.point(again.to(6, 0));
        yield* stands(() => away(flying, boxes(hosts()[0]?.firstElementChild), 6));
        assert.strictEqual(hosts().length, 1);
        yield* again.point(again.to(0, 300), { keys: '[/MouseLeft]' });
        yield* settles(() => hosts()[0]?.getAttribute(DragImage.image) === 'leaving');
        assert.isNull(cardOf('Section'));
        yield* animationsOf(hosts()[0] ?? document.body).finish;
        yield* settles(() => hosts().length === 0);
    }),
);

it.live(
    'stays in the hand when the list it came from goes, and leaves with its mount',
    Effect.fnUntraced(function* () {
        yield* Effect.gen(function* () {
            const { to, point } = yield* hand('Section', yield* openCase(DragImageCases.flat));
            const stood = boxes(cardOf('Section'));
            const inHand = () => away(stood, boxes(hosts()[0]?.firstElementChild), 250, 40);
            yield* point(to(100, 20), to(250, 40));
            yield* stands(inHand);
            page.getByRole('button', { name: 'Close Draft' })
                .element()
                .dispatchEvent(new MouseEvent('click', { bubbles: true }));
            yield* settles(() => cardOf('Section') === null);
            assert.isTrue(hosts()[0]?.matches(':popover-open'));
            assert.isBelow(inHand(), 0.6);
        }).pipe(Effect.scoped);
        assert.deepStrictEqual(hosts(), []);
        yield* Effect.promise(() => userEvent.pointer({ keys: '[/MouseLeft]' }));
    }),
);

it.live(
    'shows what a person entered, drew and scrolled, and takes nothing from the card',
    Effect.fnUntraced(function* () {
        const opened = yield* openCase(DragImageCases.form);
        const card = cardOf('Plan');
        const parts = (root: Element | null | undefined) => ({
            text: root?.querySelector('input')?.value,
            checked: [...(root?.querySelectorAll<HTMLInputElement>('[type=radio]') ?? [])].map((radio) => radio.checked),
            chosen: root?.querySelector('select')?.value,
            drawn: [...(root?.querySelector('canvas')?.getContext('2d')?.getImageData(1, 1, 1, 1).data ?? [])],
            scrolled: root?.querySelector('pre')?.scrollTop,
        });
        const [name, , large] = card?.querySelectorAll('input') ?? [];
        yield* Effect.promise(() => userEvent.fill(name ?? document.body, 'Ground floor'));
        Object.assign(large ?? {}, { checked: true });
        Object.assign(card?.querySelector('select') ?? {}, { value: 'Issued' });
        card?.querySelector('canvas')?.getContext('2d')?.fillRect(0, 0, 4, 4);
        card?.querySelector('pre')?.scrollTo(0, 30);
        const entered = { text: 'Ground floor', checked: [false, true], chosen: 'Issued', drawn: [0, 0, 0, 255], scrolled: 30 };
        assert.deepStrictEqual(parts(card), entered);
        const at = opened.within(page.getByLabelText('Plan', { exact: true }));
        yield* opened.point({ ...at(8, 8), keys: '[MouseLeft>]' }, at(100, 60), at(200, 80));
        yield* Effect.promise(() => expect.poll(() => parts(hosts()[0])).toEqual(entered));
        assert.deepStrictEqual(parts(card), entered);
        assert.strictEqual(document.querySelectorAll('#name-Plan').length, 1);
        yield* opened.point({ keys: '[/MouseLeft]' });
    }),
);
