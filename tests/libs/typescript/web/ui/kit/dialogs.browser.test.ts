import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Number } from 'effect';
import { type Locator, page, userEvent } from 'vitest/browser';
import { DialogCases } from '#/kit/dialogs.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string) => page.getByRole('button', { name, exact: true });

const field = (name: string) => page.getByRole('textbox', { name });

const toast = (index: number) => page.getByRole('dialog', { name: `Sheet ${index} saved` });

const stack = page.getByRole('region', { name: 'Notifications' });

const layers = page.getByTestId('layers');

const styles = page.getByTestId('styles');

const backdrop = page.getByTestId('backdrop');

const click = (locator: Locator) => Effect.promise(() => userEvent.click(locator));

const enters = (locator: Locator) => Effect.promise(() => expect.poll(() => locator.element().contains(document.activeElement)).toBe(true));

const shows = (locator: Locator) => Effect.promise(() => expect.element(locator).toBeVisible());

const read = (locator: Locator, variable: string) => globalThis.Number.parseFloat(getComputedStyle(locator.element()).getPropertyValue(variable));

const getBox = (locator: Locator) => locator.element().getBoundingClientRect();

const openDrawer = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    const openedCase = yield* openCase(state);
    yield* click(button('Open layers'));
    yield* enters(layers);
    return openedCase;
});

const openStack = Effect.gen(function* () {
    const openedCase = yield* openDrawer(DialogCases.stack);
    const { height } = getBox(layers);
    yield* click(button('Open styles'));
    yield* openedCase.expectFocus(styles);
    return { ...openedCase, height };
});

const openToasts = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0], count: number) {
    const openedCase = yield* openCase(state);
    yield* Effect.forEach(Array.makeBy(count, Number.increment), (index) => Effect.andThen(click(button('Save sheet')), shows(toast(index))), { discard: true });
    return openedCase;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'goes on at the next row once a dialog has deleted the row it was opened from',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(DialogCases.rows);
        yield* keyboard('{Tab}{Tab}{Enter}');
        yield* expectFocus(button('Delete'));
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(button('Delete A2')).not.toBeInTheDocument());
        yield* expectFocus(button('Delete A3'));
    }),
);

it.live(
    'types at once in the second step of a dialog, and ends at the button that opened the first',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(DialogCases.steps);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(button('Next'));
        yield* keyboard('{Enter}');
        yield* expectFocus(field('Name'));
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
        yield* expectFocus(button('New sheet'));
    }),
);

it.live(
    'closes on Escape after its pressed button turned disabled',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(DialogCases.modal);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(button('Save'));
        yield* keyboard('{Enter}');
        yield* expectFocus(page.getByRole('dialog', { name: 'Export' }));
        yield* keyboard('{Escape}');
        yield* expectFocus(button('Export'));
    }),
);

it.live(
    'opens a long dialog on its text, with no focus on a button out of sight',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(DialogCases.long);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(page.getByRole('dialog', { name: 'Export' }));
        yield* keyboard('{Tab}');
        yield* expectFocus(button('Save'));
    }),
);

it.live(
    'closes a panel beside the page once a person presses into an embedded page',
    Effect.fnUntraced(function* () {
        const { container, expectFocus, keyboard, expectStatus } = yield* openCase(DialogCases.beside);
        yield* Effect.promise(() => expect.poll(() => container.querySelector('iframe')?.contentDocument?.querySelectorAll('input').length).toBe(1));
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(page.getByRole('button', { name: 'Save' }));
        yield* Effect.promise(() =>
            expect
                .poll(async () => {
                    await userEvent.click(page.getByTitle('Preview'));
                    return document.activeElement === container.querySelector('iframe');
                })
                .toBe(true),
        );
        yield* expectStatus('Reports', 'focus-out');
    }),
);

it.live(
    'takes the name typed in a dialog that an open menu holds',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(DialogCases.menu);
        yield* click(page.getByRole('menuitem', { name: 'Rename' }));
        yield* click(field('Layer name'));
        yield* keyboard('Walls');
        yield* Effect.promise(() => expect.element(field('Layer name')).toHaveValue('Walls'));
    }),
);

it.live(
    'follows the pointer from where a moving drawer is grabbed',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openDrawer(DialogCases.slow);
        const toPoint = coordsIn(layers);
        const { top } = getBox(layers);
        yield* pointer({ ...toPoint(20, 20), keys: '[MouseLeft>]' }, toPoint(20, 60), toPoint(20, 120));
        yield* Effect.sleep('400 millis');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* Effect.promise(() => expect.element(layers).not.toHaveAttribute('data-swiping'));
        yield* pointer({ ...toPoint(20, 140), keys: '[MouseLeft>]' }, toPoint(20, 141), toPoint(20, 142));
        yield* Effect.promise(() => expect.element(layers).toHaveAttribute('data-swiping'));
        assert.isAbove(getBox(layers).top - top, 50);
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'shows the lowest part of a drawer from the top at its first snap point',
    Effect.fnUntraced(function* () {
        yield* openDrawer(DialogCases.top);
        yield* Effect.promise(() => expect.poll(() => getBox(layers).bottom).toBeCloseTo(100, 0));
    }),
);

it.live(
    'fades the backdrop as fast as a swipe takes its drawer away',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openDrawer(DialogCases.holdExit);
        const toPoint = coordsIn(layers);
        yield* pointer({ ...toPoint(20, 20), keys: '[MouseLeft>]' }, toPoint(20, 120), toPoint(20, 220), { keys: '[/MouseLeft]' });
        yield* Effect.promise(() => expect.element(layers).toHaveAttribute('data-swipe-dismiss'));
        yield* Effect.promise(() => expect.poll(() => read(backdrop, '--drawer-swipe-strength')).toBe(read(layers, '--drawer-swipe-strength')));
    }),
);

it.live(
    'tells the drawer below how far the one above it is swiped',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openStack;
        const toPoint = coordsIn(styles);
        yield* pointer({ ...toPoint(20, 20), keys: '[MouseLeft>]' }, toPoint(20, 40), toPoint(20, 80));
        yield* Effect.promise(() => expect.poll(() => read(layers, '--drawer-swipe-progress')).toBeGreaterThan(0.2));
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'gives a drawer its height back once the shorter one above it has closed',
    Effect.fnUntraced(function* () {
        const { height, keyboard } = yield* openStack;
        yield* Effect.promise(() => expect.poll(() => getBox(layers).height).toBeLessThan(height));
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(styles).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.poll(() => getBox(layers).height).toBe(height));
    }),
);

it.live(
    'goes on typing in a field after a toast is closed with the mouse',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openToasts(DialogCases.toasts, 2);
        yield* click(field('Note'));
        yield* keyboard('ro');
        yield* click(button('Dismiss sheet-2'));
        yield* Effect.promise(() => expect.element(toast(2)).not.toBeInTheDocument());
        yield* expectFocus(field('Note'));
        yield* keyboard('of');
        yield* Effect.promise(() => expect.element(field('Note')).toHaveValue('roof'));
    }),
);

it.live(
    'keeps a toast that was pulled out and back',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openToasts(DialogCases.toasts, 1);
        const toPoint = coordsIn(toast(1));
        yield* pointer({ ...toPoint(8, 8), keys: '[MouseLeft>]' }, toPoint(58, 8), toPoint(108, 8), toPoint(88, 8), toPoint(68, 8));
        yield* Effect.promise(() => expect.element(toast(1)).toHaveAttribute('data-swiping'));
        yield* Effect.sleep('200 millis');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* Effect.promise(() => expect.element(toast(1)).not.toHaveAttribute('data-swiping'));
        yield* Effect.promise(() => expect.element(toast(1)).not.toHaveAttribute('data-swipe-direction'));
        yield* expectStatus('Reports', '');
    }),
);

it.live(
    'comes back from the toasts to the field it left with F6, past their last button',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openToasts(DialogCases.toasts, 1);
        yield* click(field('Note'));
        yield* keyboard('{F6}');
        yield* expectFocus(stack);
        yield* keyboard('{Tab}');
        yield* expectFocus(toast(1));
        yield* keyboard('{Tab}');
        yield* expectFocus(button('Dismiss sheet-1'));
        yield* keyboard('{Tab}');
        yield* expectFocus(field('Note'));
    }),
);

it.live(
    'grows a toast with the details opened in it',
    Effect.fnUntraced(function* () {
        yield* openToasts(DialogCases.detailed, 1);
        const { height } = getBox(toast(1));
        yield* click(page.getByText('Steps'));
        yield* Effect.promise(() => expect.poll(() => getBox(toast(1)).height).toBeGreaterThan(height + 80));
    }),
);

it.live(
    'takes the height of the stack from the toast behind one that is still leaving',
    Effect.fnUntraced(function* () {
        const { container } = yield* openToasts(DialogCases.detailed, 1);
        yield* attachElement('style', { textContent: '[data-ending-style] { opacity: 0; transition: opacity 60s }' });
        yield* click(page.getByText('Steps'));
        yield* click(button('Save sheet'));
        yield* shows(toast(2));
        const { height } = getBox(toast(1));
        yield* click(button('Dismiss sheet-2'));
        yield* Effect.promise(() => expect.poll(() => [container.querySelectorAll('[data-ending-style]').length, read(stack, '--toast-frontmost-height')]).toStrictEqual([1, height]));
    }),
);
