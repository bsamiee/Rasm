import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { vi } from 'vitest';
import { page } from 'vitest/browser';
import { ToastsCases } from '#/overlays/toasts.cases';

// --- [VALUES] --------------------------------------------------------------------------

const FRAME = 16;

// --- [FIXTURES] ------------------------------------------------------------------------

const getButton = (name: string) => page.getByRole('button', { name, exact: true });

const getToast = (name: string) => page.getByRole('dialog', { name });

const waitForToast = (name: string) => Effect.promise(() => expect.element(getToast(name)).toBeVisible());

const waitForRemoval = (name: string) => Effect.promise(() => expect.element(getToast(name)).not.toBeInTheDocument());

const waitForAnswer = (text: string) => Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent(text));

const waitForAnimations = Effect.andThen(
    Effect.promise(() => vi.waitUntil(() => document.querySelector('[data-starting-style]') === null)),
    Effect.suspend(() => animationsOf(document.body).finish),
);

const swipe = Effect.fnUntraced(function* (name: string, offsets: Array.NonEmptyReadonlyArray<number>, pause: number) {
    const swipeArea = getToast(name).element().querySelector('.part-Toasts-swipe-area');
    assert.isNotNull(swipeArea);
    const { right, top } = swipeArea.getBoundingClientRect();
    const start = performance.now();
    const dispatch = (type: string, offset: number, time: number) =>
        Effect.andThen(
            Effect.sync(() => {
                const event = new PointerEvent(type, { clientX: right - 6 + offset, clientY: top + 6, pointerId: 7, pointerType: 'touch', isPrimary: true, buttons: type === 'pointerup' ? 0 : 1, bubbles: true, cancelable: true, composed: true });
                swipeArea.dispatchEvent(Object.defineProperty(event, 'timeStamp', { value: start + time }));
            }),
            nextFrame,
        );
    yield* dispatch('pointerdown', 0, 0);
    yield* Effect.forEach(offsets, (offset, index) => dispatch('pointermove', offset, FRAME * (index + 1)));
    yield* Effect.sleep(pause);
    yield* dispatch('pointerup', Array.lastNonEmpty(offsets), FRAME * (offsets.length + 1) + pause);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'stacks toasts of unequal height by even steps and opens them with even gaps',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.stacked);
        const names = ['Sheet renamed', 'Export finished', 'Success: Sheet published'] as const;
        const waitForEvenSpacing = (measure: (front: DOMRect, behind: DOMRect) => number, tolerance: number) =>
            Effect.promise(() =>
                vi.waitUntil(
                    () => {
                        const [front, middle, last] = names.map((name) => getToast(name).element().getBoundingClientRect());
                        return front !== undefined && middle !== undefined && last !== undefined && measure(front, middle) > 1 && Math.abs(measure(front, middle) - measure(middle, last)) <= tolerance;
                    },
                    { timeout: 5000 },
                ),
            );
        yield* Effect.forEach(names, waitForToast);
        yield* waitForEvenSpacing((front, behind) => front.top - behind.top, 2);
        const heights = new Set(names.map((name) => getToast(name).element().getBoundingClientRect().height));
        assert.isAbove(heights.size, 1);

        yield* Effect.promise(() => getToast('Sheet renamed').hover());
        yield* Effect.promise(() => vi.waitUntil(() => document.querySelector('.part-Toasts[data-expanded]') !== null));
        yield* waitForEvenSpacing((front, behind) => front.top - behind.bottom, 1);
    }),
);

it.live(
    'grows from the top edge where it stands at the top',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.centered);
        yield* waitForToast('Sheet renamed');
        yield* waitForAnimations;
        const front = getToast('Sheet renamed').element().getBoundingClientRect();
        const behind = getToast('Export finished').element();
        const popup = behind.querySelector('.part-Toasts-popup');
        assert.isNotNull(popup);
        const { clipPath } = getComputedStyle(popup);
        assert.isAbove(behind.getBoundingClientRect().height, front.bottom - front.top);
        assert.notMatch(clipPath, /^inset\(0px round/v);
        assert.closeTo((front.width - behind.getBoundingClientRect().width) / front.width, 0.05, 0.01);
    }),
);

it.live(
    'keeps the element of a toast that grows',
    Effect.fnUntraced(function* () {
        const { pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('rename');
        yield* waitForToast('Sheet renamed');
        yield* waitForAnimations;
        const element = getToast('Sheet renamed').element();
        const { top, bottom } = element.getBoundingClientRect();
        yield* pressButton('explain');
        yield* Effect.promise(() => expect.element(page.getByText('title blocks', { exact: false }).first()).toBeVisible());
        yield* Effect.promise(() => expect.poll(() => Math.abs(element.getBoundingClientRect().bottom - bottom)).toBeLessThan(1));
        assert.strictEqual(getToast('Sheet renamed').element(), element);
        assert.isBelow(element.getBoundingClientRect().top, top);
    }),
);

it.live.each([
    { way: 'far', offsets: [40, 80, 120, 160], pause: 200 },
    { way: 'fast', offsets: [6, 18, 40], pause: 0 },
] as const)(
    'goes with a $way swipe to its own side and says so',
    Effect.fnUntraced(function* ({ offsets, pause }) {
        const { pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('remove');
        yield* waitForToast('Sheet removed');
        yield* waitForAnimations;
        yield* swipe('Sheet removed', offsets, pause);
        yield* waitForAnswer('swipe');
        yield* waitForRemoval('Sheet removed');
    }),
);

it.live.each([
    { way: 'a short, slow swipe', offsets: [10, 20], pause: 200 },
    { way: 'a swipe taken back', offsets: [60, 120, 160, 120, 60, 10], pause: 200 },
    { way: 'a fast swipe to the other side', offsets: [-40, -120, -200], pause: 0 },
] as const)(
    'comes back from $way',
    Effect.fnUntraced(function* ({ offsets, pause }) {
        const { pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('remove');
        yield* waitForToast('Sheet removed');
        yield* waitForAnimations;
        const card = getToast('Sheet removed').element().querySelector('.part-ToastProvider-content');
        assert.isNotNull(card);
        const { left } = card.getBoundingClientRect();
        yield* swipe('Sheet removed', offsets, pause);
        yield* Effect.promise(() => expect.poll(() => Math.round(card.getBoundingClientRect().left - left)).toBe(0));
        assert.strictEqual(page.getByRole('status').element().textContent, '');
    }),
);

it.live(
    'lets a mouse select its text',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn, pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('export');
        yield* waitForToast('Export finished');
        yield* waitForAnimations;
        const text = page.getByText('Twelve sheets', { exact: false }).first();
        const pointIn = coordsIn(text);
        yield* pointer({ ...pointIn(2, 8), keys: '[MouseLeft>]' }, pointIn(60, 8), pointIn(140, 8), { keys: '[/MouseLeft]' });
        assert.isNotEmpty(getSelection()?.toString());
        assert.isNull(document.querySelector('[data-dragging]'));
    }),
);

it.live(
    'is entered by F6, left by Escape, and gives focus back',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus, pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('remove');
        yield* waitForToast('Sheet removed');
        yield* waitForAnimations;
        yield* keyboard('{F6}');
        yield* expectFocus(page.getByRole('region', { name: 'Notifications' }).first());
        yield* keyboard('{Tab}');
        yield* expectFocus(getToast('Sheet removed'));
        yield* keyboard('{Escape}');
        yield* waitForAnswer('escape');
        yield* waitForRemoval('Sheet removed');
        yield* expectFocus(getButton('remove'));
    }),
);

it.live.each([{ way: 'the pointer rests on it' }, { way: 'the keyboard is in it' }] as const)(
    'stays while $way, and goes after that',
    Effect.fnUntraced(function* ({ way }) {
        const { keyboard, pointer, coordsIn, pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('copy');
        yield* waitForToast('Link copied');
        yield* way === 'the keyboard is in it' ? keyboard('{F6}') : Effect.promise(() => getToast('Link copied').hover());
        yield* Effect.promise(() => vi.waitUntil(() => document.querySelector('.part-Toasts[data-expanded]') !== null));
        yield* Effect.sleep('1600 millis');
        yield* waitForToast('Link copied');
        yield* way === 'the keyboard is in it' ? keyboard('{F6}') : pointer(coordsIn(getButton('publish'))(2, 2));
        yield* waitForRemoval('Link copied');
    }),
);

it.live(
    'gives a sign when it is posted again, and a card of its own to an id that returns',
    Effect.fnUntraced(function* () {
        const { pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('rename');
        yield* waitForToast('Sheet renamed');
        yield* waitForAnimations;
        const first = getToast('Sheet renamed').element();
        yield* pressButton('rename');
        yield* Effect.promise(() => vi.waitUntil(() => first.getAnimations({ subtree: true }).length > 0));
        yield* waitForAnimations;
        yield* pressButton('replace');
        yield* Effect.promise(() => vi.waitUntil(() => !first.isConnected));
        yield* waitForToast('Sheet renamed');
        assert.lengthOf(document.querySelectorAll('.part-ToastProvider-root'), 1);
    }),
);

it.live(
    'tells the outcome of running work in the toast that announced it',
    Effect.fnUntraced(function* () {
        const { pressButton } = yield* openCase(ToastsCases.page);
        yield* pressButton('save');
        yield* waitForToast('Saving drawing');
        const element = getToast('Saving drawing').element();
        yield* waitForToast('Success: Drawing saved');
        assert.strictEqual(getToast('Success: Drawing saved').element(), element);
        yield* waitForAnswer('saved');
    }),
);

it.live(
    'reads well to assistive technology, folded and open',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(ToastsCases.tones);
        yield* Effect.promise(() => expect.poll(() => container.querySelectorAll('.part-ToastProvider-root').length).toBe(3));
        yield* waitForAnimations;

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => getToast('Success: Sheet published').hover());
        yield* Effect.promise(() => vi.waitUntil(() => document.querySelector('.part-Toasts[data-expanded]') !== null));
        yield* waitForAnimations;

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
