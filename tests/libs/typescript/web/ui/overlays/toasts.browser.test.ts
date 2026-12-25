import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, type Duration, Effect } from 'effect';
import { vi } from 'vitest';
import { page } from 'vitest/browser';
import { ToastsCases } from '#/overlays/toasts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string) => page.getByRole('button', { name, exact: true });

const toast = (name: string) => page.getByRole('dialog', { name });

const appears = (name: string) => Effect.promise(() => expect.element(toast(name)).toBeVisible());

const leaves = (name: string) => Effect.promise(() => expect.element(toast(name)).not.toBeInTheDocument());

const answers = (text: string) => Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent(text));

const settled = Effect.andThen(
    Effect.promise(() => vi.waitUntil(() => document.querySelector('[data-starting-style]') === null)),
    Effect.suspend(() => animationsOf(document.body).finish),
);

const click = (name: string) => Effect.promise(() => button(name).click());

const swipe = Effect.fnUntraced(function* (name: string, path: Array.NonEmptyReadonlyArray<number>, rested: Duration.Input) {
    const grip = toast(name).element().querySelector(`[part~='Toasts-grip']`);
    assert.isNotNull(grip);
    const { right, top } = grip.getBoundingClientRect();
    const send = (type: string, moved: number) =>
        Effect.sync(() => {
            grip.dispatchEvent(new PointerEvent(type, { clientX: right - 6 + moved, clientY: top + 6, pointerId: 1, pointerType: 'touch', isPrimary: true, bubbles: true, cancelable: true, composed: true }));
        });
    yield* send('pointerdown', 0);
    yield* Effect.forEach(path, (moved) => Effect.andThen(send('pointermove', moved), Effect.sleep('16 millis')));
    yield* Effect.sleep(rested);
    yield* send('pointerup', Array.lastNonEmpty(path));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'stacks toasts of unequal height by even steps and opens them with even gaps',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.stacked);
        const names = ['Sheet renamed', 'Export finished', 'Success: Sheet published'] as const;
        const rests = (apart: (front: DOMRect, behind: DOMRect) => number, within: number) =>
            Effect.promise(() =>
                vi.waitUntil(() => {
                    const [front, middle, last] = names.map((name) => toast(name).element().getBoundingClientRect());
                    return front !== undefined && middle !== undefined && last !== undefined && apart(front, middle) > 1 && Math.abs(apart(front, middle) - apart(middle, last)) <= within;
                }),
            );
        yield* Effect.forEach(names, appears);
        yield* rests((front, behind) => front.top - behind.top, 2);
        const heights = new Set(names.map((name) => toast(name).element().getBoundingClientRect().height));
        assert.isAbove(heights.size, 1);

        yield* Effect.promise(() => toast('Sheet renamed').hover());
        yield* Effect.promise(() => vi.waitUntil(() => document.querySelector(`[part~='Toasts'][data-expanded]`) !== null));
        yield* rests((front, behind) => front.top - behind.bottom, 1);
    }),
);

it.live(
    'grows from the top edge where it stands at the top',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.centered);
        yield* appears('Sheet renamed');
        yield* settled;
        const front = toast('Sheet renamed').element().getBoundingClientRect();
        const behind = toast('Export finished').element();
        const surface = behind.querySelector(`[part~='Toasts-popup']`);
        assert.isNotNull(surface);
        const cut = getComputedStyle(surface).clipPath;
        assert.isAbove(behind.getBoundingClientRect().height, front.bottom - front.top);
        assert.notMatch(cut, /^inset\(0px round/v);
        assert.closeTo((front.width - behind.getBoundingClientRect().width) / front.width, 0.05, 0.01);
    }),
);

it.live(
    'keeps the element of a toast that grows',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.page);
        yield* click('rename');
        yield* appears('Sheet renamed');
        yield* settled;
        const element = toast('Sheet renamed').element();
        const { top, bottom } = element.getBoundingClientRect();
        yield* click('explain');
        yield* Effect.promise(() => expect.element(page.getByText('title blocks', { exact: false }).first()).toBeVisible());
        yield* settled;
        assert.strictEqual(toast('Sheet renamed').element(), element);
        assert.closeTo(element.getBoundingClientRect().bottom, bottom, 1);
        assert.isBelow(element.getBoundingClientRect().top, top);
    }),
);

it.live.each([
    { way: 'far', path: [40, 80, 120, 160], rested: 200 },
    { way: 'fast', path: [6, 18, 40], rested: 0 },
] as const)(
    'goes with a $way swipe to its own side and says so',
    Effect.fnUntraced(function* ({ path, rested }) {
        yield* openCase(ToastsCases.page);
        yield* click('remove');
        yield* appears('Sheet removed');
        yield* settled;
        yield* swipe('Sheet removed', path, rested);
        yield* answers('swipe');
        yield* leaves('Sheet removed');
    }),
);

it.live.each([
    { way: 'a short, slow swipe', path: [10, 20], rested: 200 },
    { way: 'a swipe taken back', path: [60, 120, 160, 120, 60, 10], rested: 200 },
    { way: 'a fast swipe to the other side', path: [-40, -120, -200], rested: 0 },
] as const)(
    'comes back from $way',
    Effect.fnUntraced(function* ({ path, rested }) {
        yield* openCase(ToastsCases.page);
        yield* click('remove');
        yield* appears('Sheet removed');
        yield* settled;
        const card = toast('Sheet removed').element().querySelector(`[part~='ToastProvider-content']`);
        assert.isNotNull(card);
        const home = card.getBoundingClientRect().left;
        yield* swipe('Sheet removed', path, rested);
        yield* Effect.promise(() => expect.poll(() => Math.round(card.getBoundingClientRect().left - home)).toBe(0));
        assert.strictEqual(page.getByRole('status').element().textContent, '');
    }),
);

it.live(
    'lets a mouse select its text',
    Effect.fnUntraced(function* () {
        const { point, within } = yield* openCase(ToastsCases.page);
        yield* click('export');
        yield* appears('Export finished');
        yield* settled;
        const text = page.getByText('Twelve sheets', { exact: false }).first();
        const at = within(text);
        yield* point({ ...at(2, 8), keys: '[MouseLeft>]' }, at(60, 8), at(140, 8), { keys: '[/MouseLeft]' });
        assert.isNotEmpty(getSelection()?.toString());
        assert.isNull(document.querySelector('[data-dragging]'));
    }),
);

it.live(
    'is entered by F6, left by Escape, and gives focus back',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(ToastsCases.page);
        yield* click('remove');
        yield* appears('Sheet removed');
        yield* settled;
        yield* keys('{F6}');
        yield* focused(page.getByRole('region', { name: 'Notifications' }).first());
        yield* keys('{Tab}');
        yield* focused(toast('Sheet removed'));
        yield* keys('{Escape}');
        yield* answers('escape');
        yield* leaves('Sheet removed');
        yield* focused(button('remove'));
    }),
);

it.live.each([{ way: 'the pointer rests on it' }, { way: 'the keyboard is in it' }] as const)(
    'stays while $way, and goes after that',
    Effect.fnUntraced(function* ({ way }) {
        const { keys, point, within } = yield* openCase(ToastsCases.page);
        yield* click('copy');
        yield* appears('Link copied');
        yield* way === 'the keyboard is in it' ? keys('{F6}') : Effect.promise(() => toast('Link copied').hover());
        yield* Effect.promise(() => vi.waitUntil(() => document.querySelector(`[part~='Toasts'][data-expanded]`) !== null));
        yield* Effect.sleep('1600 millis');
        yield* appears('Link copied');
        yield* way === 'the keyboard is in it' ? keys('{F6}') : point(within(button('publish'))(2, 2));
        yield* leaves('Link copied');
    }),
);

it.live(
    'gives a sign when it is posted again, and a card of its own to an id that returns',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.page);
        yield* click('rename');
        yield* appears('Sheet renamed');
        yield* settled;
        const first = toast('Sheet renamed').element();
        yield* click('rename');
        yield* Effect.promise(() => vi.waitUntil(() => first.getAnimations({ subtree: true }).length > 0));
        yield* settled;
        yield* click('replace');
        yield* Effect.promise(() => vi.waitUntil(() => !first.isConnected));
        yield* appears('Sheet renamed');
        assert.lengthOf(document.querySelectorAll(`[part~='ToastProvider-root']`), 1);
    }),
);

it.live(
    'tells the outcome of running work in the toast that announced it',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.page);
        yield* click('save');
        yield* appears('Saving drawing');
        const element = toast('Saving drawing').element();
        yield* appears('Success: Drawing saved');
        assert.strictEqual(toast('Success: Drawing saved').element(), element);
        yield* answers('saved');
    }),
);

it.live(
    'reads well to assistive technology, folded and open',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(ToastsCases.tones);
        yield* Effect.promise(() => expect.poll(() => container.querySelectorAll(`[part~='ToastProvider-root']`).length).toBe(3));
        yield* settled;

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => toast('Success: Sheet published').hover());
        yield* Effect.promise(() => vi.waitUntil(() => document.querySelector(`[part~='Toasts'][data-expanded]`) !== null));
        yield* settled;

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
