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

const away = { coords: { x: 800, y: 600 } } as const;

const pass = (time: Duration.Input) => Effect.all([nextFrame, TestClock.adjust(time), nextFrame], { discard: true });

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
        const at = coordsIn(edit);
        yield* pointer({ ...at(2, 12), keys: '[MouseLeft>]' });
        yield* expectStatus('Log', 'open');
        yield* pointer(at(-3, 12), { keys: '[/MouseLeft]' });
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
        const moves = yield* recordEvents('hashchange');
        yield* focus(edit);
        yield* keyboard('{Enter}');
        yield* expectFocus(item('Manual'));
        yield* keyboard(' ');
        yield* Effect.promise(() => expect.poll(() => moves().map(({ newURL }) => new URL(newURL).hash)).toStrictEqual(['#Manual']));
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
        yield* shows(item('Share'));
        const at = coordsIn(item('Share'));
        yield* pointer(at(70, 14), at(72, 16));
        yield* shows(item('Mail'));
        yield* pointer(at(87, 21), at(102, 25), at(116, 30), at(130, 34));
        yield* highlights('Copy');
        yield* pointer({ ...at(130, 34), keys: '[MouseLeft]' });
        yield* expectStatus('Log', 'open pick Copy close');
    }),
);

it.effect(
    'leaves a submenu open for its delay once the pointer is on another command',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openCase(MenusCases.slowShare);
        yield* press(edit);
        yield* shows(item('Share'));
        const at = coordsIn(item('Share'));
        yield* pointer(at(70, 14), at(72, 16));
        yield* highlights('Share');
        yield* pass('1 second');
        yield* shows(item('Mail'));
        yield* pointer(at(69, 29), at(68, 44), at(67, 59), at(66, 74));
        yield* highlights('Paste');
        yield* pass('1 second');
        yield* shows(item('Mail'));
        yield* pass('5 seconds');
        yield* hides(item('Mail'));
    }),
);

it.effect(
    'opens a menu that still fades at once for a pointer that comes back',
    Effect.fnUntraced(function* () {
        const { container, pointer, coordsIn } = yield* openCase(MenusCases.hover);
        yield* attachElement('style', { textContent: '.popup { transition: opacity 60s } .popup[data-ending-style] { opacity: 0 }' });
        const at = coordsIn(edit);
        yield* pointer(away, at(20, 10), at(22, 12));
        yield* pass('5 seconds');
        yield* expands(edit);
        yield* pointer(away);
        yield* pass('1 second');
        yield* Effect.promise(() => expect.poll(() => container.querySelector('.popup[data-ending-style]')).not.toBeNull());
        yield* pointer(at(20, 10), at(22, 12));
        yield* pass(0);
        yield* expands(edit);
    }),
);

it.effect(
    'leaves the caret in the field a person types in until the pointer reaches a command',
    Effect.fnUntraced(function* () {
        const { expectFocus, pointer, coordsIn } = yield* openCase(MenusCases.hoverFilter);
        yield* pointer(away);
        yield* focus(nameField);
        const at = coordsIn(edit);
        yield* pointer(at(20, 10), at(22, 12));
        yield* pass('5 seconds');
        yield* shows(item('Paste'));
        yield* pass(0);
        yield* expectFocus(nameField);
        const on = coordsIn(item('Paste'));
        yield* pointer(on(20, 10), on(22, 12));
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
        const on = coordsIn(item('Paste'));
        yield* pointer(on(20, 10), on(22, 12));
        yield* highlights('Paste');
        yield* pointer(away);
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
        const at = coordsIn(page.getByRole('button', { name: 'Products' }));
        yield* pointer(away, at(45, 15), at(47, 15));
        yield* pass('5 seconds');
        yield* shows(link('Products one'));
        yield* pointer(at(80, 20), at(113, 25), at(140, 29), at(179, 35), at(245, 45), at(377, 65));
        yield* pass(0);
        yield* shows(link('Products one'));
        yield* focus(link('Products one'));
        yield* keyboard('{ArrowDown}');
        yield* expectFocus(link('Products two'));
        yield* keyboard('{ArrowLeft}');
        yield* expectFocus(link('Products one'));
    }),
);
