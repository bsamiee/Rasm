import { assert, expect, it, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, FiberMap } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { DragDropCases } from '#/drag/drop.cases';

// --- [VALUES] --------------------------------------------------------------------------

const microtask = Effect.promise(() => Promise.resolve());
const settle = Effect.promise(() => document.body.animate([], 100).finished);

const start = 'board: Draft Review Issued | Draft: Plan Section Detail | Review: Roof | Issued: ';

// --- [FIXTURES] ------------------------------------------------------------------------

const grip = (name: string) => page.getByRole('button', { name: `Move ${name}`, exact: true });
const partOf = (name: string) => document.querySelector(`[data-drag-drop-item="${name}"], [data-drag-drop-zone="${name}"]`) ?? document.body;

const middle = (element: Element, across = 0.5, down = 0.5) => {
    const { left, top, width, height } = element.getBoundingClientRect();
    return { x: left + width * across, y: top + height * down };
};

const carryFile = (name: string, type: string) => {
    const dataTransfer = new DataTransfer();
    dataTransfer.items.add(new File(['0'], name, { type }));
    return (on: string, event: 'dragenter' | 'dragleave' | 'dragover' | 'drop', across?: number, down?: number) =>
        Effect.sync(() => {
            const { x, y } = middle(partOf(on), across, down);
            partOf(on).dispatchEvent(new DragEvent(event, { dataTransfer, bubbles: true, cancelable: true, clientX: x, clientY: y }));
        });
};

const click = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const clickInPlace = (name: string) =>
    Effect.sync(() => {
        page.getByRole('button', { name, exact: true })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
    });

const drawBeforeTasks = Effect.gen(function* () {
    const fork = yield* FiberMap.makeRuntime<never, number>();
    const request = globalThis.requestAnimationFrame.bind(globalThis);
    const cancel = globalThis.cancelAnimationFrame.bind(globalThis);
    const requests = vi.spyOn(globalThis, 'requestAnimationFrame');
    const cancels = vi.spyOn(globalThis, 'cancelAnimationFrame').mockImplementation((id) => {
        cancel(id);
        fork(id, Effect.void);
    });
    yield* Effect.addFinalizer(() =>
        Effect.sync(() => {
            requests.mockRestore();
            cancels.mockRestore();
        }),
    );
    const requestEarly: typeof requestAnimationFrame = (draw) => {
        const id = request(draw);
        const drawEarly = Effect.sync(() => {
            cancel(id);
            draw(performance.now());
        });
        fork(id, Effect.andThen(Effect.repeat(microtask, { times: 100 }), drawEarly));
        return id;
    };
    Array.replicate(requestEarly, 20).forEach((early) => {
        requests.mockImplementationOnce(early);
    });
});

const handleOf = (name: string) => {
    const element = grip(name).element();
    assert.instanceOf(element, HTMLElement);
    return element;
};

const open = Effect.fnUntraced(function* (state: (typeof DragDropCases)[keyof typeof DragDropCases]) {
    const opened = yield* openCase(state);
    yield* Effect.addFinalizer(() => opened.pointer({ keys: '[/MouseLeft]' }));
    return {
        ...opened,
        to: (name: string, across?: number, down?: number) => opened.pointer({ coords: middle(partOf(name), across, down) }),
        grab: (name: string, across?: number, down?: number) => opened.pointer({ coords: middle(partOf(name), across, down), keys: '[MouseLeft>]' }),
        press: (name: string) => opened.pointer({ coords: middle(grip(name).element()), keys: '[MouseLeft>]' }),
        release: opened.pointer({ keys: '[/MouseLeft]' }),
        aims: (text: string | RegExp) => opened.expectStatus('Aim', text),
        lists: (text: string | RegExp) => opened.expectStatus('Lists', text),
        logs: (text: string | RegExp) => opened.expectStatus('Log', text),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(['board', 'turned', 'mirrored'] as const)(
    'moves cards between columns and columns among each other, a full column and one of the wrong kind refusing: %s',
    Effect.fnUntraced(function* (state) {
        const { aims, lists, press, release, to } = yield* open(DragDropCases[state]);
        yield* press('Plan');
        yield* to('Roof', 0.5, 0.1);
        yield* aims('Review/Roof');
        yield* release;
        yield* press('Section');
        yield* to('Roof');
        yield* aims('full at 2');
        yield* release;
        yield* lists('board: Draft Review Issued | Draft: Section Detail | Review: Plan Roof | Issued: ');
        yield* press('Draft');
        yield* to('Issued', state === 'mirrored' ? 0.1 : 0.9);
        yield* aims('board/end');
        yield* release;
        yield* lists('board: Review Issued Draft | Draft: Section Detail | Review: Plan Roof | Issued: ');
    }),
);

it.live(
    'lands in the column a card still touches when it is let go in the gutter, and goes home when it touches none',
    Effect.fnUntraced(function* () {
        const { aims, lists, logs, pointer, press, release } = yield* open(DragDropCases.board);
        const { right, top } = partOf('Draft').getBoundingClientRect();
        yield* press('Plan');
        yield* pointer({ coords: { x: right + 15, y: top + 85 } });
        yield* aims('Review/end');
        yield* release;
        yield* lists('board: Draft Review Issued | Draft: Section Detail | Review: Roof Plan | Issued: ');
        yield* press('Section');
        yield* pointer({ coords: { x: 400, y: 600 } });
        yield* aims('nowhere');
        yield* release;
        yield* logs(/\| cancelled$/v);
    }),
);

it.live(
    'drops where the mark showed when the page moves under a resting pointer, and looks again when the page is scrolled',
    Effect.fnUntraced(function* () {
        const { aims, grab, lists, release, to } = yield* open(DragDropCases.long);
        yield* grab('Plan', 0.1, 0.25);
        yield* to('R4', 0.5, 0.2);
        yield* aims('Review/R4');
        yield* Effect.sync(() => partOf('Review').scrollTo({ top: 200, behavior: 'instant' }));
        yield* aims('Review/R9');
        yield* Effect.sync(() =>
            page
                .getByRole('button', { name: 'Push down' })
                .element()
                .dispatchEvent(new MouseEvent('click', { bubbles: true })),
        );
        yield* aims('Review/R7');
        yield* release;
        yield* lists(/ R6 Plan R7 /v);
    }),
);

it.live(
    'measures a handful of rows per move in a list of 5,000, and puts a card where it was let go',
    Effect.fnUntraced(function* () {
        const { aims, grab, release, to } = yield* open(DragDropCases.long);
        yield* grab('Plan', 0.1, 0.25);
        yield* to('R3');
        yield* aims('Review/R3');
        const measured = vi.spyOn(Element.prototype, 'getBoundingClientRect');
        const before = measured.mock.calls.length;
        yield* to('R5', 0.4);
        yield* aims('Review/R5');
        const spent = measured.mock.calls.length - before;
        measured.mockRestore();
        yield* release;

        assert.isBelow(spent, 200);
    }),
);

it.live(
    'copies while the key of the system is held, told to a hand that rests, and moves again once it is let go',
    Effect.fnUntraced(function* () {
        const { aims, keyboard, lists, mod, press, release, to } = yield* open(DragDropCases.board);
        const key = mod === 'Meta' ? 'Alt' : 'Control';
        yield* press('Plan');
        yield* to('Issued');
        yield* aims('Issued/end');
        yield* keyboard(`{${key}>}`);
        yield* release;
        yield* keyboard(`{/${key}}`);
        yield* lists('board: Draft Review Issued | Draft: Plan Section Detail | Review: Roof | Issued: Plan copy');
    }),
);

it.live(
    'waits in the air for an answer, then lands or goes home',
    Effect.fnUntraced(function* () {
        const { lists, press, release, to } = yield* open(DragDropCases.asks);
        const inAir = () => document.querySelectorAll('[data-drag-image]').length;
        yield* press('Plan');
        yield* to('Issued');
        yield* Effect.scoped(Effect.andThen(drawBeforeTasks, release));
        yield* Effect.promise(() => document.body.animate([], 100).finished);

        assert.strictEqual(inAir(), 1);

        yield* click('Leave it');
        yield* Effect.promise(() => expect.poll(inAir).toBe(0));
        yield* lists(start);
        yield* press('Plan');
        yield* to('Issued');
        yield* release;
        yield* click('Move it');
        yield* Effect.promise(() => expect.poll(inAir).toBe(0));
        yield* lists('board: Draft Review Issued | Draft: Section Detail | Review: Roof | Issued: Plan');
    }),
);

it.live(
    'holds a column on its line however the hand drifts',
    Effect.fnUntraced(function* () {
        const { aims, pointer, press, release, lists } = yield* open(DragDropCases.lines);
        const { x } = middle(partOf('Review'), 0.3);
        yield* press('Draft');
        yield* pointer({ coords: { x, y: 560 } });
        yield* aims('board/Issued');
        yield* release;
        yield* lists(/^board: Review Draft Issued/v);
    }),
);

it.live(
    'sorts cards that are links, and opens none of them',
    Effect.fnUntraced(function* () {
        const { grab, lists, release, to } = yield* open(DragDropCases.links);
        yield* grab('A1');
        yield* to('A3', 0.5, 0.9);
        yield* release;
        yield* lists('sheets: A2 A3 A1');

        assert.strictEqual(location.hash, '');
    }),
);

it.live(
    'gives a tile the cell the hand is in',
    Effect.fnUntraced(function* () {
        const { lists, press, release, to } = yield* open(DragDropCases.grid);
        yield* press('T1');
        yield* to('T5', 0.2, 0.8);
        yield* release;
        yield* lists('tiles: T2 T3 T4 T5 T1 T6 T7 T8');
    }),
);

it.live.each(['outline', 'outlineTurned'] as const)(
    'keeps the depth of a layer held by its name, nests it by the way sideways, and never into itself: %s',
    Effect.fnUntraced(function* (state) {
        const { aims, grab, lists, pointer, release, to } = yield* open(DragDropCases[state]);
        yield* grab('Notes', 0.5);
        yield* to('Doors', 0.5, 0.06);
        yield* aims('root/Doors');
        const across = middle(partOf('Doors'), 0.6, 0.06);
        const back = middle(partOf('Doors'), 0.4, 0.06);
        yield* pointer({ coords: state === 'outline' ? across : back });
        yield* aims('Walls/end');
        yield* release;
        yield* lists('root: Walls Doors | Walls: Inner Outer Notes | Doors: ');
        yield* grab('Walls', 0.5);
        yield* to('Outer', 0.5);
        yield* release;
        yield* lists('root: Walls Doors | Walls: Inner Outer Notes | Doors: ');
    }),
);

it.live.each(['canvas', 'canvasTurned'] as const)(
    'leaves a note at the step nearest to where it was let go, however it is held, joins ports and empties into the bin: %s',
    Effect.fnUntraced(function* (state) {
        const { aims, grab, logs, expectStatus, release, to, pointer } = yield* open(DragDropCases[state]);
        const held = middle(partOf('Note'), 0.7, 0.6);
        yield* grab('Note', 0.7, 0.6);
        yield* pointer({ coords: { x: held.x + 9, y: held.y + 1 } }, { coords: { x: held.x + 1, y: held.y } });
        yield* aims('canvas@40,40');
        yield* release;
        yield* expectStatus('Spots', 'Note@40,40 Out@160,20 In@160,120');
        yield* grab('Out');
        yield* to('In');
        yield* aims('In.center');
        yield* release;
        yield* grab('Note');
        yield* to('bin');
        yield* aims('bin.center');
        yield* release;
        yield* logs(/move to In\.center \| pointer lifts Note \| move to bin\.center$/v);
    }),
);

it.live(
    'moves by keys inside a list, across columns and out of a full one, in sight and with focus kept',
    Effect.fnUntraced(function* () {
        const { aims, expectFocus, keyboard, lists, logs } = yield* open(DragDropCases.board);
        yield* Effect.sync(() => handleOf('Plan').focus());
        yield* keyboard('{Enter}');
        yield* aims('Draft/Section');
        yield* keyboard('{ArrowDown}{ArrowDown}');
        yield* aims('Draft/end');
        yield* keyboard('{Home}{ArrowRight}');
        yield* aims('Review/Roof');
        yield* keyboard('{Tab}');
        yield* aims('Issued/end');
        yield* keyboard('{Enter}');
        yield* lists('board: Draft Review Issued | Draft: Section Detail | Review: Roof | Issued: Plan');
        yield* expectFocus(grip('Plan'));
        yield* keyboard('{Enter}{Escape}');
        yield* logs('keyboard lifts Plan | move to Issued/end | keyboard lifts Plan | cancelled');
        yield* keyboard('{Enter}{ArrowLeft}{Enter}');
        yield* lists(/Review: Plan Roof/v);
        yield* expectFocus(grip('Plan'));
        yield* Effect.sync(() => {
            handleOf('Section').focus();
            handleOf('Section').blur();
        });
        yield* clickInPlace('Push down');
        yield* settle;

        assert.strictEqual(document.activeElement, document.body);
    }),
);

it.live(
    'brings a place chosen by key into sight, and ends when the lifted card is taken away',
    Effect.fnUntraced(function* () {
        const { aims, keyboard, logs } = yield* open(DragDropCases.thirty);
        yield* Effect.sync(() => handleOf('R1').focus());
        yield* keyboard(`{Enter}${'{ArrowDown}'.repeat(12)}`);
        yield* aims('Review/R14');
        const { bottom } = partOf('Review').getBoundingClientRect();
        assert.isAtMost(partOf('R14').getBoundingClientRect().bottom, bottom + 1);

        yield* Effect.sync(() =>
            page
                .getByRole('button', { name: 'Withdraw' })
                .element()
                .dispatchEvent(new MouseEvent('click', { bubbles: true })),
        );
        yield* logs('keyboard lifts R1 | cancelled');
    }),
);

it.live(
    'moves with presses alone, as a screen reader makes them, to a card, to the end of a list and into an empty one',
    Effect.fnUntraced(function* () {
        const { lists } = yield* open(DragDropCases.board);
        yield* click('Move Roof');
        yield* click('Move Section');
        yield* lists('board: Draft Review Issued | Draft: Plan Roof Section Detail | Review:  | Issued: ');
        yield* click('Move Plan');
        yield* click('End of Issued');
        yield* lists('board: Draft Review Issued | Draft: Roof Section Detail | Review:  | Issued: Plan');
    }),
);

it.live(
    'puts everything back on Escape and keeps the release from pressing',
    Effect.fnUntraced(function* () {
        const { aims, keyboard, lists, logs, pointer, press, release, to } = yield* open(DragDropCases.board);
        yield* press('Plan');
        yield* to('Issued');
        yield* aims('Issued/end');
        yield* keyboard('{Escape}');
        yield* pointer({ coords: middle(grip('Plan').element()) });
        yield* release;
        yield* settle;
        yield* logs(/^pointer lifts Plan \| (?:rests at Issued\/end \| )?cancelled$/v);
        yield* lists(start);
    }),
);

it.live(
    'takes a file from outside between the cards of a list, and refuses one of another kind',
    Effect.fnUntraced(function* () {
        const { aims, logs } = yield* open(DragDropCases.board);
        const sheet = carryFile('plan.pdf', '');
        yield* sheet('Issued', 'dragenter');
        yield* sheet('Issued', 'dragover');
        yield* aims('Issued/end');
        yield* sheet('Issued', 'drop');
        yield* logs('Issued/end gets plan.pdf without ');
    }),
);

it.live(
    'scrolls a list under a file held at its edge, until the file has left the page',
    Effect.fnUntraced(function* () {
        const { logs } = yield* open(DragDropCases.intake);
        const sheet = carryFile('plan.pdf', '');
        const list = partOf('Review');
        yield* sheet('Review', 'dragenter');
        yield* sheet('Review', 'dragover');
        yield* settle;
        assert.strictEqual(list.scrollTop, 0);
        yield* sheet('Review', 'dragover', 0.5, 0.97);
        yield* Effect.promise(() => expect.poll(() => list.scrollTop).toBeGreaterThan(80));
        yield* sheet('Review', 'dragleave');
        yield* settle;
        const left = list.scrollTop;
        yield* settle;
        assert.strictEqual(list.scrollTop, left);
        yield* sheet('Review', 'dragenter');
        yield* sheet('Review', 'drop');
        yield* logs(/^Review\/R\d+ gets plan\.pdf without $/v);
    }),
);

it.live(
    'takes a card out of a mount that shares nothing with its own but the page, by pointer and by key, where the zone names its type',
    Effect.fnUntraced(function* () {
        const { aims, expectFocus, keyboard, logs, press, release, to } = yield* open(DragDropCases.shelves);
        yield* press('Hall');
        yield* to('Door', 0.5, 0.1);
        yield* aims(/film: film\/Door/v);
        yield* release;
        yield* logs(/film takes Hall from library/v);
        yield* logs(/Hall left library/v);
        yield* press('Stair');
        yield* to('Tag');
        yield* aims(/^library: nowhere/v);
        yield* release;
        yield* logs(/library cancels/v);
        yield* Effect.sync(() => handleOf('Stair').focus());
        yield* keyboard('{Enter}{ArrowDown}');
        yield* aims(/film: film\/Hall/v);
        yield* keyboard('{ArrowDown}{Enter}');
        yield* logs(/film takes Stair from library/v);
        yield* expectFocus(grip('Stair'));
    }),
);

it.live(
    'sorts the tags of a card by its own mount and the card by the one around it',
    Effect.fnUntraced(function* () {
        const { grab, logs, release, to } = yield* open(DragDropCases.tags);
        yield* grab('wall');
        yield* to('door', 0.9);
        yield* release;
        yield* logs('Plan: wall to tags/end');
        yield* grab('Plan', 0.8, 0.2);
        yield* to('Roof', 0.8, 0.8);
        yield* release;
        yield* logs('Plan: wall to tags/end | cards: Plan to cards/end');
    }),
);

it.live(
    'leaves a still row out of a selection, keeps the place of a pinned one, and tells where a hand rests',
    Effect.fnUntraced(function* () {
        const { aims, logs, press, release, to } = yield* open(DragDropCases.locked);
        yield* press('A3');
        yield* to('Cover', 0.5, 0.1);
        yield* logs(/^pointer lifts A1\+A3/v);
        yield* aims('pinned');
        yield* to('Old', 0.5, 0.9);
        yield* logs(/rests at archive\/end$/v);
        yield* release;
        yield* press('A2');
        yield* to('Old');
        yield* release;
        yield* logs(/move to archive\/end$/v);
    }),
);

it.live(
    'counts a place in days and steps on a surface that has no fixed size, by hand and by key',
    Effect.fnUntraced(function* () {
        const { aims, grab, keyboard, pointer, release } = yield* open(DragDropCases.week);
        const { x, y } = middle(partOf('Shift'));
        const { scrollWidth, scrollHeight } = partOf('week');
        yield* grab('Shift');
        yield* pointer({ coords: { x: x + (scrollWidth / 7) * 3 + 5, y: y + (scrollHeight / 60) * 4 + 1 } });
        yield* aims('week@3,4');
        yield* keyboard('{Escape}');
        yield* release;
        yield* Effect.sync(() => handleOf('Shift').focus());
        yield* keyboard('{Enter}{ArrowRight}{ArrowDown}{Shift>}{ArrowDown}{/Shift}');
        yield* aims('week@1,6');
    }),
);

it.live.each(['hand', 'key'] as const)(
    'keeps a card at home when the shelf it is held over closes, and clears the mark there when its own closes: by %s',
    Effect.fnUntraced(function* (way) {
        const { aims, keyboard, lists, logs, press, release, to } = yield* open(DragDropCases.shelves);
        const lift =
            way === 'hand'
                ? Effect.andThen(press('Hall'), to('Door', 0.5, 0.1))
                : Effect.andThen(
                      Effect.sync(() => handleOf('Hall').focus()),
                      keyboard('{Enter}{Tab}'),
                  );
        const letGo = way === 'hand' ? release : keyboard('{Enter}');
        yield* lift;
        yield* aims(/film: film\/Door/v);
        yield* clickInPlace('Remove Door');
        yield* aims(/film: film\/end/v);
        yield* clickInPlace('Close film');
        yield* settle;
        yield* letGo;
        yield* settle;
        yield* lists('library: Hall Stair | film:  | notes: Tag');
        yield* logs(/^(?!.*left)/v);
    }),
);

it.live(
    'clears the mark of a shelf when the one a card was lifted from closes, and lands before the next card when its neighbor is taken away',
    Effect.fnUntraced(function* () {
        const { aims, keyboard, lists } = yield* open(DragDropCases.shelves);
        yield* Effect.sync(() => handleOf('Stair').focus());
        yield* keyboard('{Enter}{Tab}{Enter}');
        yield* lists('library: Hall | film: Stair Door | notes: Tag');
        yield* Effect.sync(() => handleOf('Hall').focus());
        yield* keyboard('{Enter}{Tab}{ArrowDown}');
        yield* aims(/film: film\/Door/v);
        yield* clickInPlace('Remove Door');
        yield* aims(/film: film\/end/v);
        yield* clickInPlace('Close library');
        yield* aims(/film: nowhere/v);
    }),
);

it.live(
    'lands nothing on a list that lies behind a panel, under the hand or beside it',
    Effect.fnUntraced(function* () {
        const { aims, lists, press, release, to } = yield* open(DragDropCases.shelves);
        const panel = yield* attachElement('div');
        const { left, top, width, height } = partOf('film').getBoundingClientRect();
        panel.style.cssText = `position: fixed; background: canvas; left: ${left - 10}px; top: ${top - 10}px; width: ${width + 20}px; height: ${height + 20}px`;
        yield* press('Hall');
        yield* to('Door');
        yield* to('Door', 0.6);
        yield* aims(/^library: nowhere$/v);
        yield* release;
        yield* lists('library: Hall Stair | film: Door | notes: Tag');
    }),
);

it.live(
    'stops scrolling under a resting hand once its card is taken away',
    Effect.fnUntraced(function* () {
        const { logs, press, to } = yield* open(DragDropCases.thirty);
        const list = partOf('Review');
        yield* press('Plan');
        yield* to('Review', 0.5, 0.5);
        yield* to('Review', 0.5, 0.95);
        yield* Effect.promise(() => expect.poll(() => list.scrollTop).toBeGreaterThan(20));
        yield* clickInPlace('Withdraw');
        yield* logs('pointer lifts Plan | cancelled');
        const { scrollTop } = list;
        yield* settle;

        assert.isAbove(list.scrollHeight - list.clientHeight - scrollTop, 0);
        assert.strictEqual(list.scrollTop, scrollTop);
    }),
);

it.live(
    'finds the rows of a selection of 5,000 once as it is lifted',
    Effect.fnUntraced(function* () {
        const { grab, logs, release, to } = yield* open(DragDropCases.selection);
        const searches = vi.spyOn(Element.prototype, 'querySelectorAll');
        yield* grab('R1', 0.1, 0.25);
        yield* to('Plan', 0.4);
        yield* logs(/^pointer lifts R1\+R2\+/v);
        const count = searches.mock.calls.length;
        searches.mockRestore();
        yield* release;

        assert.isBelow(count, 500);
    }),
);

it.live.each(['grid', 'gridMirrored'] as const)(
    'takes a tile one cell the way of each arrow, and back: %s',
    Effect.fnUntraced(function* (state) {
        const { aims, keyboard } = yield* open(DragDropCases[state]);
        const forward = state === 'grid' ? 'ArrowRight' : 'ArrowLeft';
        const back = state === 'grid' ? 'ArrowLeft' : 'ArrowRight';
        yield* Effect.sync(() => handleOf('T5').focus());
        yield* Effect.forEach(
            [
                ['ArrowUp', 'tiles/T2'],
                ['ArrowDown', 'tiles/T6'],
                ['ArrowDown', 'tiles/end'],
                ['ArrowUp', 'tiles/T6'],
                [forward, 'tiles/T7'],
                [back, 'tiles/T6'],
                [back, 'tiles/T4'],
            ] as const,
            ([key, place], index) => Effect.andThen(keyboard(index === 0 ? `{Enter}{${key}}` : `{${key}}`), aims(place)),
            { discard: true },
        );
    }),
);

it.live(
    'gives a file let go over the tags of a card to the board around it, which takes files where the tags do not',
    Effect.fnUntraced(function* () {
        const { logs } = yield* open(DragDropCases.tags);
        const sheet = carryFile('plan.pdf', 'application/pdf');
        yield* sheet('door', 'dragenter');
        yield* sheet('door', 'dragover');
        yield* sheet('door', 'drop');
        yield* logs(/^cards: plan\.pdf to cards\//v);
    }),
);

it.live(
    'ends a drag of the browser that lost its end with its row, at the next move of the pointer',
    Effect.fnUntraced(function* () {
        const { logs, press, release, to } = yield* open(DragDropCases.shelves);
        yield* Effect.sync(() => {
            partOf('Hall').setAttribute('draggable', 'true');
            partOf('Hall').dispatchEvent(new DragEvent('dragstart', { dataTransfer: new DataTransfer(), bubbles: true, cancelable: true }));
            partOf('Hall').removeAttribute('draggable');
        });
        yield* logs('library lifts Hall');
        yield* to('Tag');
        yield* logs('library lifts Hall | library cancels');
        yield* press('Stair');
        yield* to('Door', 0.5, 0.1);
        yield* release;
        yield* logs(/film takes Stair from library/v);
    }),
);
