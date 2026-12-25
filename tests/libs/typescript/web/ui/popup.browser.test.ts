import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { PopupCases } from '#/popup.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const clickButton = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

const pressKeys = (text: string) => Effect.promise(() => userEvent.keyboard(text));

const expectText = (name: string, text: string) => Effect.promise(() => expect.poll(() => document.querySelector(`[aria-label='${name}']`)?.textContent).toBe(text));

const expectVisible = (name: string) => Effect.promise(() => expect.element(page.getByRole('dialog', { name, exact: true })).toBeVisible());

const expectAbsent = (name: string) => Effect.promise(() => expect.element(page.getByRole('dialog', { name, exact: true })).not.toBeInTheDocument());

const swipeDown = Effect.gen(function* () {
    const title = page.getByRole('heading', { name: 'Layers' }).element();
    const { left, top } = title.getBoundingClientRect();
    const send = (type: string, travel: number) => Effect.sync(() => title.dispatchEvent(new PointerEvent(type, { clientX: left + 20, clientY: top + 4 + travel, pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: 1, bubbles: true, cancelable: true, composed: true })));
    yield* send('pointerdown', 0);
    yield* Effect.forEach(
        Array.makeBy(8, (step) => (step + 1) * 40),
        (travel) => Effect.andThen(send('pointermove', travel), Effect.sleep('16 millis')),
    );
    yield* send('pointerup', 320);
    yield* Effect.sleep('300 millis');
});

const clickOutside = Effect.promise(() => userEvent.click(document.body, { position: { x: 40, y: 40 }, force: true }));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { way: 'Escape', reason: 'escape-key', requestClose: pressKeys('{Escape}'), notice: 'Press Escape again to close' },
    { way: 'a press beside it', reason: 'outside-press', requestClose: clickOutside, notice: 'Do that again to close' },
    { way: 'a swipe', reason: 'swipe', requestClose: swipeDown, notice: 'Do that again to close' },
])(
    'asks once before $way closes it, forgets the question when the person goes on, and tells its owner of the second alone',
    Effect.fnUntraced(function* ({ reason, requestClose, notice }) {
        yield* openCase(PopupCases.asking);
        yield* clickButton('Layers');
        yield* expectVisible('Layers');
        yield* requestClose;
        yield* expectText('Notice of Layers', notice);
        yield* Effect.promise(() => page.getByLabelText('Note on Layers').click());
        yield* pressKeys('a');
        yield* expectText('Notice of Layers', '');
        yield* requestClose;
        yield* expectText('Notice of Layers', notice);
        yield* expectText('Requests', 'open');
        yield* requestClose;
        yield* expectAbsent('Layers');
        yield* expectText('Requests', `open ${reason}`);
        yield* clickButton('Layers');
        yield* expectText('Notice of Layers', '');
        yield* clickButton('Close Layers');
        yield* expectAbsent('Layers');
    }),
);

it.live(
    'stays as often as it is asked while blocked, and puts focus on the reason',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.blocked);
        yield* clickButton('Layers');
        yield* expectText('Notice of Layers', 'Upload is running');
        yield* pressKeys('{Escape}{Escape}{Escape}{Escape}');
        yield* clickButton('Close Layers');
        yield* expectVisible('Layers');
        yield* expectText('Requests', 'open');
        yield* Effect.promise(() => expect.element(page.getByLabelText('Notice of Layers')).toHaveFocus());
    }),
);

it.live(
    'gives focus back to the one of its triggers that opened it',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.free);
        yield* clickButton('Layers again');
        yield* expectVisible('Layers');
        yield* pressKeys('{Escape}');
        yield* expectAbsent('Layers');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Layers again' })).toHaveFocus());
    }),
);

it.live(
    'opens and closes by the word of an owner who holds its state',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.controlled);
        yield* clickButton('Layers');
        yield* expectText('Requests', 'open');
        yield* expectAbsent('Layers');
        yield* clickButton('Take over');
        yield* expectVisible('Layers');
        yield* pressKeys('{Escape}');
        yield* expectText('Requests', 'open escape-key');
        yield* expectVisible('Layers');
    }),
);

it.live(
    'keeps the keys of the page while a layer or a menu is open, and gives them back once the last has closed',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.asking);
        yield* pressKeys('{Alt>}s{/Alt}');
        yield* expectText('Saves', '1');
        yield* clickButton('Layers');
        yield* clickButton('Styles');
        yield* expectVisible('Styles');
        yield* pressKeys('{Escape}');
        yield* expectText('Notice of Styles', 'Press Escape again to close');
        yield* expectText('Notice of Layers', '');
        yield* pressKeys('{Escape}');
        yield* expectAbsent('Styles');
        yield* pressKeys('{Alt>}s{/Alt}{Escape}{Escape}');
        yield* expectAbsent('Layers');
        yield* expectText('Saves', '1');
        yield* clickButton('Actions');
        yield* Effect.promise(() => expect.element(page.getByRole('menuitem', { name: 'Copy' })).toBeVisible());
        yield* pressKeys('{Alt>}s{/Alt}{Escape}');
        yield* Effect.promise(() => expect.element(page.getByRole('menu')).not.toBeInTheDocument());
        yield* expectText('Saves', '1');
        yield* pressKeys('{Alt>}s{/Alt}');
        yield* expectText('Saves', '2');
    }),
);

it.live(
    'asks in the language of its region',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.persian);
        yield* clickButton('Layers');
        yield* expectVisible('Layers');
        yield* pressKeys('{Escape}');
        yield* expectText('Notice of Layers', 'برای بستن دوباره Escape را بزنید');
    }),
);
