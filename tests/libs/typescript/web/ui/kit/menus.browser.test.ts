import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { type Duration, Effect } from 'effect';
import { TestClock } from 'effect/testing';
import { type Locator, page, userEvent } from 'vitest/browser';
import { MenusCases } from '#/kit/menus.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const edit = page.getByRole('button', { name: 'Edit' });

const nameField = page.getByRole('textbox', { name: 'Name' });

const filter = page.getByRole('searchbox', { name: 'Filter' });

const item = (name: string) => page.getByRole('menuitem', { name, exact: true });

const link = (name: string) => page.getByRole('link', { name });

const focus = (locator: Locator) => Effect.sync(() => locator.element().focus());

const press = (locator: Locator) => Effect.promise(() => userEvent.click(locator));

const shows = (locator: Locator) => Effect.promise(() => expect.element(locator).toBeVisible());

const isUnderPointer = (locator: Locator) => {
    const { left, top, width, height } = locator.element().getBoundingClientRect();
    return locator.element().contains(document.elementFromPoint(left + width / 2, top + height / 2));
};

const takesPointer = (locator: Locator) => Effect.promise(() => expect.poll(() => isUnderPointer(locator)).toBe(true));

const hides = (locator: Locator) => Effect.promise(() => expect.element(locator).not.toBeInTheDocument());

const expands = (locator: Locator) => Effect.promise(() => expect.element(locator).toHaveAttribute('aria-expanded', 'true'));

const highlights = (...names: readonly string[]) =>
    Effect.promise(() =>
        expect
            .poll(() =>
                page
                    .getByRole('menuitem')
                    .elements()
                    .filter((element) => element.matches('[data-highlighted]'))
                    .map(({ textContent }) => textContent),
            )
            .toStrictEqual(names),
    );

const outsidePoint = { coords: { x: 800, y: 600 } } as const;

const advanceClock = (time: Duration.Input) => Effect.all([nextFrame, TestClock.adjust(time), nextFrame], { discard: true });

const readerPress = (locator: Locator) =>
    Effect.sync(() => {
        const init = { bubbles: true, cancelable: true, composed: true, button: 0, detail: 0 };
        const contact = { ...init, isPrimary: true, pointerType: 'mouse', width: 1, height: 1, pressure: 0 };
        [new PointerEvent('pointerdown', contact), new MouseEvent('mousedown', init), new PointerEvent('pointerup', contact), new MouseEvent('mouseup', init), new PointerEvent('click', contact)].forEach((event) => {
            locator.element().dispatchEvent(event);
        });
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'opens under its own name for a press of a screen reader, and stays open on its first command',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openCase(MenusCases.commands);
        yield* readerPress(edit);
        yield* expectFocus(item('Copy'));
        yield* shows(page.getByRole('menu', { name: 'Edit commands', exact: true }));
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'open pick Copy close');
    }),
);

it.live(
    'stays open for a press that slips off the edge of its button',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(MenusCases.commands);
        const toPoint = coordsIn(edit);
        yield* pointer({ ...toPoint(2, 12), keys: '[MouseLeft>]' });
        yield* expectStatus('Log', 'open');
        yield* pointer(toPoint(-3, 12), { keys: '[/MouseLeft]' });
        yield* press(item('Paste'));
        yield* expectStatus('Log', 'open pick Paste close');
    }),
);

it.live(
    'opens once for an Enter held down, and picks nothing with it',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(MenusCases.commands);
        yield* focus(edit);
        yield* keyboard('{Enter>6/}');
        yield* highlights('Copy');
        yield* keyboard('{ArrowDown}');
        yield* highlights('Paste');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'open pick Paste close');
    }),
);

it.live(
    'follows a link by Space',
    Effect.fnUntraced(function* () {
        const { expectFocus, recordEvents, keyboard, expectStatus } = yield* openCase(MenusCases.links);
        const readHashChanges = yield* recordEvents('hashchange');
        yield* focus(edit);
        yield* keyboard('{Enter}');
        yield* expectFocus(item('Manual'));
        yield* keyboard(' ');
        yield* Effect.promise(() => expect.poll(() => readHashChanges().map(({ newURL }) => new URL(newURL).hash)).toStrictEqual(['#Manual']));
        yield* expectStatus('Log', 'open pick Manual');
    }),
);

it.live(
    'goes on at the next file once the highlighted one is deleted',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openCase(MenusCases.files);
        yield* focus(edit);
        yield* keyboard('{Enter}');
        yield* expectFocus(item('one.txt'));
        yield* keyboard('{ArrowDown}{Enter}');
        yield* expectFocus(item('three.txt'));
        yield* highlights('three.txt');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'open pick two.txt pick three.txt');
    }),
);

it.live(
    'picks the command beside an open submenu that the pointer stops on',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(MenusCases.share);
        yield* press(edit);
        yield* takesPointer(item('Share'));
        const toPoint = coordsIn(item('Share'));
        yield* pointer(toPoint(70, 14), toPoint(72, 16));
        yield* shows(item('Mail'));
        yield* pointer(toPoint(87, 21), toPoint(102, 25), toPoint(116, 30), toPoint(130, 34));
        yield* highlights('Copy');
        yield* pointer({ ...toPoint(130, 34), keys: '[MouseLeft]' });
        yield* expectStatus('Log', 'open pick Copy close');
    }),
);

it.effect(
    'leaves a submenu open for its delay once the pointer is on another command',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openCase(MenusCases.slowShare);
        yield* press(edit);
        yield* takesPointer(item('Share'));
        const toPoint = coordsIn(item('Share'));
        yield* pointer(toPoint(70, 14), toPoint(72, 16));
        yield* highlights('Share');
        yield* advanceClock('1 second');
        yield* shows(item('Mail'));
        yield* pointer(toPoint(69, 29), toPoint(68, 44), toPoint(67, 59), toPoint(66, 74));
        yield* highlights('Paste');
        yield* advanceClock('1 second');
        yield* shows(item('Mail'));
        yield* advanceClock('5 seconds');
        yield* hides(item('Mail'));
    }),
);

it.effect(
    'opens a menu that still fades at once for a pointer that comes back',
    Effect.fnUntraced(function* () {
        const { container, pointer, coordsIn } = yield* openCase(MenusCases.hover);
        yield* attachElement('style', { textContent: '.popup { transition: opacity 60s } .popup[data-ending-style] { opacity: 0 }' });
        const toPoint = coordsIn(edit);
        yield* pointer(outsidePoint, toPoint(20, 10), toPoint(22, 12));
        yield* advanceClock('5 seconds');
        yield* expands(edit);
        yield* pointer(outsidePoint);
        yield* advanceClock('1 second');
        yield* Effect.promise(() => expect.poll(() => container.querySelector('.popup[data-ending-style]')).not.toBeNull());
        yield* pointer(toPoint(20, 10), toPoint(22, 12));
        yield* advanceClock(0);
        yield* expands(edit);
    }),
);

it.effect(
    'leaves the caret in the field a person types in until the pointer reaches a command',
    Effect.fnUntraced(function* () {
        const { expectFocus, pointer, coordsIn } = yield* openCase(MenusCases.hoverFilter);
        yield* pointer(outsidePoint);
        yield* focus(nameField);
        const toPoint = coordsIn(edit);
        yield* pointer(toPoint(20, 10), toPoint(22, 12));
        yield* advanceClock('5 seconds');
        yield* shows(item('Paste'));
        yield* advanceClock(0);
        yield* expectFocus(nameField);
        const toItemPoint = coordsIn(item('Paste'));
        yield* pointer(toItemPoint(20, 10), toItemPoint(22, 12));
        yield* expectFocus(filter);
    }),
);

it.live(
    'walks from the last match back to the filter, and picks no command the pointer has left',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(MenusCases.filter);
        yield* focus(edit);
        yield* keyboard('{Enter}');
        yield* highlights('Copy');
        yield* keyboard('{ArrowUp}');
        yield* highlights();
        yield* keyboard('{ArrowUp}');
        yield* highlights('Delete');
        const toItemPoint = coordsIn(item('Paste'));
        yield* pointer(toItemPoint(20, 10), toItemPoint(22, 12));
        yield* highlights('Paste');
        yield* pointer(outsidePoint);
        yield* highlights();
        yield* keyboard('{Enter}{ArrowDown}');
        yield* highlights('Copy');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'open pick Copy close');
    }),
);

it.effect(
    'keeps the panel of a site menu for a pointer that crosses another button on its way, and walks its links by the arrow keys',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, pointer, coordsIn } = yield* openCase(MenusCases.site);
        const toPoint = coordsIn(page.getByRole('button', { name: 'Products' }));
        yield* pointer(outsidePoint, toPoint(45, 15), toPoint(47, 15));
        yield* advanceClock('5 seconds');
        yield* shows(link('Products one'));
        yield* pointer(toPoint(80, 20), toPoint(113, 25), toPoint(140, 29), toPoint(179, 35), toPoint(245, 45), toPoint(377, 65));
        yield* advanceClock(0);
        yield* shows(link('Products one'));
        yield* focus(link('Products one'));
        yield* keyboard('{ArrowDown}');
        yield* expectFocus(link('Products two'));
        yield* keyboard('{ArrowLeft}');
        yield* expectFocus(link('Products one'));
    }),
);
