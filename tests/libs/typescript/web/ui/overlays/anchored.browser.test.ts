import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { type Locator, page, userEvent } from 'vitest/browser';
import { AnchoredCases } from '#/overlays/anchored.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string) => page.getByRole('button', { name, exact: true });

const hover = (locator: Locator) => Effect.promise(() => locator.hover());

const expectVisible = (locator: Locator) => Effect.promise(() => expect.element(locator).toBeVisible());

const expectHidden = (locator: Locator) => Effect.promise(() => expect.poll(() => locator.query()?.checkVisibility() ?? false).toBe(false));

const readHints = () => [...document.querySelectorAll<HTMLElement>('.part-Tooltip-popup')].filter((tooltip) => tooltip.checkVisibility()).map((tooltip) => [...tooltip.children].map((child) => child.firstElementChild?.textContent ?? child.textContent));

const expectHint = (...texts: readonly unknown[]) => Effect.promise(() => expect.poll(readHints).toStrictEqual([texts]));

const expectNoHint = () => Effect.promise(() => expect.poll(readHints).toStrictEqual([]));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'names a popover by its title, gives it the focus of its first field and gives the focus back',
    Effect.fnUntraced(function* () {
        const { container, keyboard, expectFocus, expectStatus, pressButton } = yield* openCase(AnchoredCases.page);
        yield* pressButton('Filter');
        yield* expectVisible(page.getByRole('dialog', { name: 'Filter' }));
        yield* expectFocus(page.getByRole('textbox', { name: 'Name' }));
        const violations = yield* Effect.promise(() => scanAccessibility(container));

        expect(violations.filter(({ outcome }) => outcome === 'violations')).toStrictEqual([]);

        yield* keyboard('{Escape}');
        yield* expectHidden(page.getByRole('dialog', { name: 'Filter' }));
        yield* expectFocus(button('Filter'));
        yield* expectStatus('Requests', 'true false');
    }),
);

it.live(
    'takes the name of the button it stands at, and moves from one to the other with its content',
    Effect.fnUntraced(function* () {
        const { pressButton } = yield* openCase(AnchoredCases.page);
        yield* pressButton('Walls');
        yield* expectVisible(page.getByRole('dialog', { name: 'Walls' }).getByText('About walls'));
        yield* pressButton('Doors');
        yield* expectVisible(page.getByRole('dialog', { name: 'Doors' }).getByText('About doors'));
    }),
);

it.live(
    'leaves the button of a modal popover to the pointer, and closes at a press on it',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn, pressButton } = yield* openCase(AnchoredCases.page);
        const trigger = button('Lock').element();
        const at = coordsIn(button('Lock'));
        yield* pressButton('Lock');
        yield* expectVisible(page.getByRole('dialog', { name: 'Lock' }));
        yield* pointer({ coords: { x: 2, y: 2 } }, at(6, 6));
        yield* nextFrame;
        yield* pointer(at(8, 8));

        yield* Effect.promise(() => expect.poll(() => trigger.matches(':hover')).toBe(true));

        yield* pressButton('Lock');
        yield* expectHidden(page.getByRole('dialog', { name: 'Lock' }));
    }),
);

it.live(
    'stands beside a place nobody pressed, without taking the focus, and lets an owner decide',
    Effect.fnUntraced(function* () {
        const { expectFocus, expectStatus, pressButton } = yield* openCase(AnchoredCases.controlled);
        yield* pressButton('Zoom');
        yield* expectVisible(page.getByRole('dialog', { name: 'Zoom level' }));
        yield* expectFocus(button('Zoom'));
        yield* pressButton('Filter');
        yield* expectStatus('Requests', 'true');

        expect(page.getByRole('dialog', { name: 'Filter' }).query()).toBeNull();
    }),
);

it.live(
    'shows what a link leads to while the pointer rests on it, and keeps the link a link',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(AnchoredCases.page);
        const link = page.getByRole('link', { name: 'the first plan' });
        yield* hover(link);
        yield* expectVisible(page.getByText('Plan of 1931'));

        expect(
            link
                .element()
                .getAttributeNames()
                .filter((name) => name.startsWith('aria-')),
        ).toStrictEqual([]);

        yield* keyboard('{Escape}');
        yield* expectHidden(page.getByText('Plan of 1931'));
    }),
);

it.live(
    'tells the name, the keys and the reason a control carries, the whole of a text that is cut, and nothing a person already reads',
    Effect.fnUntraced(function* () {
        yield* openCase(AnchoredCases.page);
        yield* hover(button('Undo'));

        yield* expectHint('Undo', expect.stringMatching(/Z$/v));

        yield* hover(button('Save'));
        yield* expectNoHint();
        yield* hover(button('Remove'));

        yield* expectHint('Nothing is selected');

        yield* hover(page.getByText('Section', { exact: true }));
        yield* expectNoHint();
        yield* hover(page.getByText('Courtyard section through the north stair'));

        yield* expectHint('Courtyard section through the north stair');
    }),
);

it.live(
    'opens at once for the keyboard, closes by Escape or by the press of its control, and stays closed until the control is met again',
    Effect.fnUntraced(function* () {
        const { keyboard, pressButton } = yield* openCase(AnchoredCases.page);
        yield* hover(page.getByText(/^Drawn after/v));
        yield* expectNoHint();
        yield* Effect.sync(() => button('Bold').element().focus());
        yield* keyboard('{Tab}');

        yield* expectHint('Undo', expect.stringMatching(/Z$/v));

        yield* keyboard('{Escape}');
        yield* expectNoHint();
        yield* hover(button('Undo'));
        yield* pressButton('Undo');
        yield* Effect.sleep('200 millis');
        yield* expectNoHint();
    }),
);

it.live(
    'tells a finger why a control does not answer, and what one is while it is held, without pressing it',
    Effect.fnUntraced(function* () {
        yield* openCase(AnchoredCases.page);
        yield* hover(page.getByText(/^Drawn after/v));
        yield* expectNoHint();
        const touch = (name: string, type: string) =>
            Effect.sync(() =>
                button(name)
                    .element()
                    .dispatchEvent(new PointerEvent(type, { pointerType: 'touch', isPrimary: true, bubbles: true, cancelable: true, composed: true })),
            );
        yield* touch('Remove', 'pointerdown');

        yield* expectHint('Nothing is selected');

        yield* Effect.promise(() => userEvent.click(document.body, { position: { x: 5, y: 5 }, force: true }));
        yield* expectNoHint();
        yield* touch('Undo', 'pointerdown');

        yield* expectHint('Undo', expect.stringMatching(/Z$/v));

        yield* touch('Undo', 'pointerup');
        const click = new MouseEvent('click', { bubbles: true, cancelable: true });
        yield* Effect.sync(() => button('Undo').element().dispatchEvent(click));

        expect(click.defaultPrevented).toBe(true);
    }),
);
