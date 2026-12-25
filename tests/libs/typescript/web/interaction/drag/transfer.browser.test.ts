import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { TransferCases } from '#/drag/transfer.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const handle = (name: string) => page.getByRole('button', { name: `Move ${name}`, exact: true });

const list = (name: string) => page.getByRole('list', { name });

const open = Effect.fnUntraced(function* (state: (typeof TransferCases)[keyof typeof TransferCases]) {
    const opened = yield* openCase(state);
    return {
        ...opened,
        press: (name: string) => opened.point({ ...opened.within(handle(name))(8, 8), keys: '[MouseLeft>]' }),
        release: opened.point({ keys: '[/MouseLeft]' }),
        lists: (text: string) => opened.reads('Lists', text),
        log: (text: string) => opened.reads('Reports', text),
        target: (text: string) => opened.reads('Target', text),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'moves a card to the place under the pointer, in its own list and in another',
    Effect.fnUntraced(function* () {
        const { lists, log, point, press, release, target, within } = yield* open(TransferCases.board);
        yield* press('Plan');
        yield* point(within(list('Draft'))(60, 70));
        yield* target('Draft/Detail');
        yield* point(within(list('Review'))(60, 10));
        yield* target('Review/Roof');
        yield* point(within(list('Issued'))(60, 90));
        yield* target('Issued/end');
        yield* release;
        yield* lists('Draft: Section Detail | Review: Roof | Issued: Plan');
        yield* log('pointer lifts Plan | move to Issued/end');
    }),
);

it.live(
    'draws the card under the pointer, and leaves nothing behind when it lands or is let go outside',
    Effect.fnUntraced(function* () {
        const { log, point, press, release, target, within } = yield* open(TransferCases.board);
        const card = handle('Section').element().closest('li');
        const from = card?.getBoundingClientRect().left ?? 0;
        yield* press('Section');
        yield* point(within(list('Review'))(60, 100));
        yield* target('Review/end');
        yield* Effect.promise(() => expect.poll(() => (card?.getBoundingClientRect().left ?? 0) - from).toBeGreaterThan(150));
        yield* point({ coords: { x: 700, y: 500 } });
        yield* target('nowhere');
        yield* release;
        yield* log('pointer lifts Section | cancelled');
        yield* Effect.promise(() => expect.poll(() => card?.getAttribute('style')).not.toContain('--transfer'));
    }),
);

it.live(
    'puts everything back on Escape and keeps the release from pressing',
    Effect.fnUntraced(function* () {
        const { keys, lists, log, point, press, release, target, within } = yield* open(TransferCases.board);
        yield* press('Plan');
        yield* point(within(list('Review'))(60, 10));
        yield* target('Review/Roof');
        yield* keys('{Escape}');
        yield* log('pointer lifts Plan | cancelled');
        yield* release;
        yield* log('pointer lifts Plan | cancelled');
        yield* lists('Draft: Plan Section Detail | Review: Roof | Issued: ');
    }),
);

it.live(
    'copies with Alt held at the drop',
    Effect.fnUntraced(function* () {
        const { keys, lists, point, press, release, target, within } = yield* open(TransferCases.board);
        yield* press('Plan');
        yield* keys('{Alt>}');
        yield* point(within(list('Review'))(60, 100));
        yield* target('Review/end');
        yield* release;
        yield* keys('{/Alt}');
        yield* lists('Draft: Plan Section Detail | Review: Roof Plan copy | Issued: ');
    }),
);

it.live(
    'takes the selection along in list order, wherever each part of it lies',
    Effect.fnUntraced(function* () {
        const { lists, log, point, press, release, within } = yield* open(TransferCases.several);
        yield* press('Detail');
        yield* point(within(list('Issued'))(60, 50), within(list('Issued'))(60, 60));
        yield* release;
        yield* lists('Draft: Plan | Review:  | Issued: Section Detail Roof');
        yield* log('pointer lifts Section+Detail+Roof | move to Issued/end');
    }),
);

it.live(
    'refuses a full list, a kind a list does not take, and a card that stays',
    Effect.fnUntraced(function* () {
        const { lists, log, point, press, release, target, within } = yield* open(TransferCases.limits);
        yield* press('Section');
        yield* point(within(list('Review'))(60, 90), within(list('Review'))(60, 100));
        yield* target('nowhere');
        yield* point(within(list('Issued'))(60, 90));
        yield* target('nowhere');
        yield* release;
        yield* press('Detail');
        yield* point(within(list('Issued'))(60, 90));
        yield* release;
        yield* press('Plan');
        yield* point(within(list('Issued'))(60, 90));
        yield* target('Issued/end');
        yield* release;
        yield* log('pointer lifts Section | cancelled | pointer lifts Plan | move to Issued/end');
        yield* lists('Draft: Section Detail | Review: Roof | Issued: Plan');
    }),
);

it.live(
    'scrolls the list under the pointer while a card rests near its end',
    Effect.fnUntraced(function* () {
        const { point, press, release, within } = yield* open(TransferCases.long);
        yield* press('Plan');
        yield* point(within(list('Review'))(60, 200), within(list('Review'))(60, 255));
        yield* Effect.promise(() => expect.poll(() => list('Review').element().scrollTop).toBeGreaterThan(300));
        yield* point(within(list('Review'))(60, 130));
        yield* release;
        yield* Effect.promise(() => expect.element(handle('Plan')).toBeInViewport());
    }),
);

it.live(
    'moves a card by keys between and inside lists, focus staying on it',
    Effect.fnUntraced(function* () {
        const { focused, keys, lists, log, target } = yield* open(TransferCases.board);
        yield* keys('{Tab}{Enter}');
        yield* target('Draft/Section');
        yield* keys('{ArrowDown}');
        yield* target('Draft/Detail');
        yield* keys('{ArrowRight}');
        yield* target('Review/end');
        yield* keys('{ArrowUp}');
        yield* target('Review/Roof');
        yield* keys('{Enter}');
        yield* lists('Draft: Section Detail | Review: Plan Roof | Issued: ');
        yield* focused(handle('Plan'));
        yield* log('key lifts Plan | move to Review/Roof');
    }),
);

it.live(
    'goes to the list on the left by the left arrow in right-to-left text',
    Effect.fnUntraced(function* () {
        const { keys, target } = yield* open(TransferCases.mirrored);
        yield* keys('{Tab}{Enter}{ArrowLeft}');
        yield* target('Review/Roof');
    }),
);

it.live(
    'lets go of a card lifted by key on Escape, a press elsewhere and focus that leaves',
    Effect.fnUntraced(function* () {
        const { keys, log, point } = yield* open(TransferCases.board);
        yield* keys('{Tab}{Enter}{Escape}');
        yield* log('key lifts Plan | cancelled');
        yield* keys('{Enter}');
        yield* point({ coords: { x: 700, y: 500 }, keys: '[MouseLeft]' });
        yield* log('key lifts Plan | cancelled | key lifts Plan | cancelled');
    }),
);

it.live(
    'moves with no drag: a press on one handle and then another, and a button that sends the card on',
    Effect.fnUntraced(function* () {
        const { focused, lists } = yield* open(TransferCases.board);
        yield* Effect.promise(() => userEvent.click(handle('Roof')));
        yield* Effect.promise(() => userEvent.click(handle('Section')));
        yield* lists('Draft: Plan Roof Section Detail | Review:  | Issued: ');
        const send = page.getByRole('button', { name: 'Send Plan on' });
        yield* Effect.sync(() => send.element().focus());
        yield* Effect.promise(() => userEvent.keyboard('{Enter}'));
        yield* lists('Draft: Roof Section Detail | Review: Plan | Issued: ');
        yield* focused(send);
    }),
);

it.live(
    'nests by how far the pointer stands from the edge, never inside itself',
    Effect.fnUntraced(function* () {
        const { lists, log, point, press, release, target, within } = yield* open(TransferCases.outline);
        const at = within(page.getByRole('tree', { name: 'Layers' }));
        yield* press('Notes');
        yield* point(at(30, 93));
        yield* target('Walls/end');
        yield* point(at(4, 94));
        yield* target('root/Doors');
        yield* point(at(60, 112));
        yield* target('Doors/end');
        yield* release;
        yield* lists('root: Walls Doors | Walls: Inner Outer | Doors: Notes');
        yield* press('Walls');
        yield* point(at(40, 50));
        yield* target('root/Doors');
        yield* point(at(4, 156));
        yield* target('root/end');
        yield* release;
        yield* lists('root: Doors Walls | Walls: Inner Outer | Doors: Notes');
        yield* log('pointer lifts Notes | move to Doors/end | pointer lifts Walls | move to root/end');
    }),
);

it.live(
    'drops into a closed folder on its middle, and beside it near its edges',
    Effect.fnUntraced(function* () {
        const { point, press, release, target, within } = yield* open(TransferCases.closed);
        const at = within(page.getByRole('tree', { name: 'Layers' }));
        yield* press('Notes');
        yield* point(at(80, 16));
        yield* target('Walls/end');
        yield* point(at(80, 30));
        yield* target('root/Doors');
        yield* release;
    }),
);

it.live(
    'splits a pane by the edge nearest to the pointer, and snaps to a grid',
    Effect.fnUntraced(function* () {
        const { keys, log, point, press, release, target, within } = yield* open(TransferCases.dock);
        const pane = within(page.getByTestId('pane'));
        yield* press('Plan');
        yield* point(pane(20, 100));
        yield* target('pane.start');
        yield* point(pane(100, 190));
        yield* target('pane.bottom');
        yield* point(pane(100, 100));
        yield* target('pane.center');
        yield* point(within(page.getByTestId('canvas'))(47, 71));
        yield* target('canvas@40,80');
        yield* release;
        yield* Effect.sync(() => handle('Plan').element().focus());
        yield* keys('{Enter}{ArrowDown}');
        yield* target('pane.start');
        yield* keys('{ArrowRight}{Enter}');
        yield* log('pointer lifts Plan | move to canvas@40,80 | key lifts Plan | move to pane.end');
    }),
);

it.live(
    'leaves a press on text inside a card alone until it travels',
    Effect.fnUntraced(function* () {
        const { log, point, target, within } = yield* open(TransferCases.board);
        const at = within(page.getByText('Section', { exact: true }));
        yield* point({ ...at(4, 6), keys: '[MouseLeft>]' }, at(6, 6), { keys: '[/MouseLeft]' });
        yield* log('');
        yield* point({ ...at(4, 6), keys: '[MouseLeft>]' }, at(4, 60));
        yield* log('pointer lifts Section');
        yield* target('Draft/end');
        yield* point({ keys: '[/MouseLeft]' });
    }),
);
