import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { PopupCases } from '#/popup.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const press = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

const keys = (text: string) => Effect.promise(() => userEvent.keyboard(text));

const reads = (name: string, text: string) => Effect.promise(() => expect.poll(() => document.querySelector(`[aria-label='${name}']`)?.textContent).toBe(text));

const stands = (name: string) => Effect.promise(() => expect.element(page.getByRole('dialog', { name, exact: true })).toBeVisible());

const leaves = (name: string) => Effect.promise(() => expect.element(page.getByRole('dialog', { name, exact: true })).not.toBeInTheDocument());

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

const pressBeside = Effect.promise(() => userEvent.click(document.body, { position: { x: 40, y: 40 }, force: true }));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { way: 'Escape', reason: 'escape-key', stray: keys('{Escape}'), notice: 'Press Escape again to close' },
    { way: 'a press beside it', reason: 'outside-press', stray: pressBeside, notice: 'Do that again to close' },
    { way: 'a swipe', reason: 'swipe', stray: swipeDown, notice: 'Do that again to close' },
])(
    'asks once before $way closes it, forgets the question when the person goes on, and tells its owner of the second alone',
    Effect.fnUntraced(function* ({ reason, stray, notice }) {
        yield* openCase(PopupCases.asking);
        yield* press('Layers');
        yield* stands('Layers');
        yield* stray;
        yield* reads('Notice of Layers', notice);
        yield* Effect.promise(() => page.getByLabelText('Note on Layers').click());
        yield* keys('a');
        yield* reads('Notice of Layers', '');
        yield* stray;
        yield* reads('Notice of Layers', notice);
        yield* reads('Requests', 'open');
        yield* stray;
        yield* leaves('Layers');
        yield* reads('Requests', `open ${reason}`);
        yield* press('Layers');
        yield* reads('Notice of Layers', '');
        yield* press('Close Layers');
        yield* leaves('Layers');
    }),
);

it.live(
    'stays as often as it is asked while blocked, and puts focus on the reason',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.blocked);
        yield* press('Layers');
        yield* reads('Notice of Layers', 'Upload is running');
        yield* keys('{Escape}{Escape}{Escape}{Escape}');
        yield* press('Close Layers');
        yield* stands('Layers');
        yield* reads('Requests', 'open');
        yield* Effect.promise(() => expect.element(page.getByLabelText('Notice of Layers')).toHaveFocus());
    }),
);

it.live(
    'gives focus back to the one of its triggers that opened it',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.free);
        yield* press('Layers again');
        yield* stands('Layers');
        yield* keys('{Escape}');
        yield* leaves('Layers');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Layers again' })).toHaveFocus());
    }),
);

it.live(
    'opens and closes by the word of an owner who holds its state',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.owned);
        yield* press('Layers');
        yield* reads('Requests', 'open');
        yield* leaves('Layers');
        yield* press('Take over');
        yield* stands('Layers');
        yield* keys('{Escape}');
        yield* reads('Requests', 'open escape-key');
        yield* stands('Layers');
    }),
);

it.live(
    'keeps the keys of the page while a layer or a menu is open, and gives them back once the last has closed',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.asking);
        yield* keys('{Alt>}s{/Alt}');
        yield* reads('Saves', '1');
        yield* press('Layers');
        yield* press('Styles');
        yield* stands('Styles');
        yield* keys('{Escape}');
        yield* reads('Notice of Styles', 'Press Escape again to close');
        yield* reads('Notice of Layers', '');
        yield* keys('{Escape}');
        yield* leaves('Styles');
        yield* keys('{Alt>}s{/Alt}{Escape}{Escape}');
        yield* leaves('Layers');
        yield* reads('Saves', '1');
        yield* press('Actions');
        yield* Effect.promise(() => expect.element(page.getByRole('menuitem', { name: 'Copy' })).toBeVisible());
        yield* keys('{Alt>}s{/Alt}{Escape}');
        yield* Effect.promise(() => expect.element(page.getByRole('menu')).not.toBeInTheDocument());
        yield* reads('Saves', '1');
        yield* keys('{Alt>}s{/Alt}');
        yield* reads('Saves', '2');
    }),
);

it.live(
    'asks in the language of its region',
    Effect.fnUntraced(function* () {
        yield* openCase(PopupCases.persian);
        yield* press('Layers');
        yield* stands('Layers');
        yield* keys('{Escape}');
        yield* reads('Notice of Layers', 'برای بستن دوباره Escape را بزنید');
    }),
);
