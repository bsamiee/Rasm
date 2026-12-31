import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Array, Effect, Fiber, Stream } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { MoveCases } from '#/pointer/move.cases';

// --- [VALUES] --------------------------------------------------------------------------

const board = page.getByTestId('board');

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof MoveCases)[keyof typeof MoveCases]) {
    const { coordsIn, expectStatus, ...rest } = yield* openCase(state);
    return { ...rest, at: coordsIn(board), reads: expectStatus, clicked: (count: number) => expectStatus('Clicks', `${count}`) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports the first move of a drag pressed, moved and released at once, and takes its click',
    Effect.fnUntraced(function* () {
        const { at, clicked, recordEvents, pointer, reads } = yield* open(MoveCases.press);
        const clicks = yield* recordEvents('click');
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(130, 60), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
        assert.deepStrictEqual(
            clicks().map(({ defaultPrevented }) => defaultPrevented),
            [true],
        );
        yield* Effect.sync(() => board.element().dispatchEvent(new MouseEvent('click', { bubbles: true })));
        yield* clicked(1);
    }),
);

it.live.each([
    { threshold: 'the threshold it is given', state: MoveCases.threshold, still: 4, drags: 5 },
    { threshold: 'the shake of a hand on a mouse', state: MoveCases.defaults, still: 3, drags: 4 },
])('leaves a press that travels less than $threshold to the click', ({ state, still, drags }) =>
    Effect.gen(function* () {
        const { at, clicked, pointer, reads } = yield* open(state);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(100 + still, 50), { keys: '[/MouseLeft]' });
        yield* clicked(1);
        yield* reads('Reports', '');
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(100 + still, 50), at(100 + drags, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', `from 100,50 | by ${drags},0 | to ${drags},0`);
        yield* clicked(1);
    }),
);

it.live(
    'keeps reporting outside the element until the release',
    Effect.fnUntraced(function* () {
        const { at, pointer, reads } = yield* open(MoveCases.press);
        yield* pointer({ ...at(390, 100), keys: '[MouseLeft>]' }, at(600, 260));
        yield* Effect.promise(() => expect.element(board).toHaveAttribute('data-dragging'));
        yield* pointer({ keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 390,100 | by 210,160 | to 210,160');
        yield* Effect.promise(() => expect.element(board).not.toHaveAttribute('data-dragging'));
    }),
);

it.live(
    'measures way and speed along right-to-left text from the right edge',
    Effect.fnUntraced(function* () {
        const { at, recordEvents, pointer, reads } = yield* open(MoveCases.mirrored);
        const downs = yield* recordEvents('pointerdown');
        const ups = yield* recordEvents('pointerup');
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(60, 70), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 40,20 | to 40,20');
        const seconds = Array.zipWith(ups(), downs(), (up, down) => (up.timeStamp - down.timeStamp) / 1000);
        yield* reads('Speed', seconds.map((time) => `${Math.round(40 / time)},${Math.round(20 / time)}`).join());
    }),
);

it.live.each([
    { box: 'turned and scaled', transform: 'rotate(30deg) scale(2)', state: MoveCases.press, to: { x: 240, y: 90 }, by: '40,30' },
    { box: 'turned upright, along its own axis', transform: 'rotate(90deg)', state: MoveCases.inline, to: { x: 240, y: 60 }, by: '40,0' },
])('measures in the pixels of a box $box', ({ transform, state, to, by }) =>
    Effect.gen(function* () {
        const { pointer, expectStatus } = yield* openCase(state, { style: `transform: ${transform}; transform-origin: 240px 140px` });
        const { left, right, top, bottom } = board.element().getBoundingClientRect();
        const at = ({ x, y }: { readonly x: number; readonly y: number }) => {
            const turned = new DOMMatrix(transform).transformPoint({ x: x - 200, y: y - 100 });
            return { coords: { x: (left + right) / 2 + turned.x, y: (top + bottom) / 2 + turned.y } };
        };
        yield* pointer({ ...at({ x: 200, y: 60 }), keys: '[MouseLeft>]' }, at(to), { keys: '[/MouseLeft]' });

        yield* expectStatus('Reports', new RegExp(`^from (?:199|200|201),(?:59|60|61) \\| by ${by} \\| to ${by}$`, 'v'));
    }),
);

it.live(
    'ends with no speed once the pointer rested before the release',
    Effect.fnUntraced(function* () {
        const { at, pointer, reads } = yield* open(MoveCases.rested);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(130, 50), at(170, 50));
        yield* Effect.sleep('60 millis');
        yield* pointer({ keys: '[/MouseLeft]' });

        yield* reads('Speed', '0,0');
    }),
);

it.live.each([
    { along: 'the axis it set out along', state: MoveCases.dominant, by: 'by 0,30 | by 0,60 | to 0,60' },
    { along: 'both axes, with an axis that binds a finger alone', state: MoveCases.touchInline, by: 'by 10,30 | by 50,60 | to 50,60' },
])('drags with a mouse along $along', ({ state, by }) =>
    Effect.gen(function* () {
        const { at, pointer, reads } = yield* open(state);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(110, 80), at(150, 110), { keys: '[/MouseLeft]' });

        yield* reads('Reports', `from 100,50 | ${by}`);
    }),
);

it.live(
    'takes a press a screen reader makes for a click, not for a drag',
    Effect.fnUntraced(function* () {
        const { clicked, reads } = yield* open(MoveCases.press);
        yield* Effect.sync(() => {
            const { left, top } = board.element().getBoundingClientRect();
            const facts = { bubbles: true, cancelable: true, composed: true, isPrimary: true, pointerId: 1, pointerType: 'mouse', clientX: left + 200, clientY: top + 100, width: 0, height: 0 };
            board.element().dispatchEvent(new PointerEvent('pointerdown', { ...facts, buttons: 1 }));
            board.element().dispatchEvent(new PointerEvent('pointerup', facts));
            board.element().dispatchEvent(new PointerEvent('click', { ...facts, detail: 1 }));
        });

        yield* clicked(1);
        yield* reads('Reports', '');
    }),
);

it.live(
    'ends a drag on Escape and keeps its later release from clicking',
    Effect.fnUntraced(function* () {
        const { at, clicked, keyboard, pointer, reads } = yield* open(MoveCases.press);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50));
        yield* reads('Reports', 'from 100,50 | by 40,0');
        yield* keyboard('{Escape}');
        yield* pointer(at(180, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 40,0 | escape');
        yield* clicked(0);
    }),
);

it.live(
    'leaves a control inside to its own press',
    Effect.fnUntraced(function* () {
        const { at, clicked, pointer, reads } = yield* open(MoveCases.threshold);
        const { left, top } = page.getByRole('button', { name: 'Rotate sheet' }).element().getBoundingClientRect();
        const from = { x: left + 8, y: top + 8 };
        yield* pointer({ coords: from, keys: '[MouseLeft>]' }, { coords: { x: from.x + 40, y: from.y } }, { keys: '[/MouseLeft]' });
        yield* clicked(1);
        yield* pointer(at(200, 150));

        yield* reads('Reports', '');
    }),
);

it.live(
    'leaves a control in a shadow root inside to its own press',
    Effect.fnUntraced(function* () {
        const { pointer, reads } = yield* open(MoveCases.threshold);
        const host = document.createElement('div');
        const control = document.createElement('button');
        yield* Effect.sync(() => {
            control.textContent = 'Lock sheet';
            host.attachShadow({ mode: 'open' }).append(control);
            board.element().append(host);
        });
        const { left, top } = control.getBoundingClientRect();
        yield* pointer({ coords: { x: left + 5, y: top + 5 }, keys: '[MouseLeft>]' }, { coords: { x: left + 45, y: top + 5 } }, { keys: '[/MouseLeft]' });
        yield* pointer({ coords: { x: left + 150, y: top + 5 }, keys: '[MouseLeft>]' }, { coords: { x: left + 190, y: top + 5 } }, { keys: '[/MouseLeft]' });

        yield* reads('Reports', /^from 150,\d+ \| by 40,0 \| to 40,0$/v);
    }),
);

it.live(
    'measures from the right edge where a stylesheet turns the text around',
    Effect.fnUntraced(function* () {
        const { at, pointer, reads } = yield* open(MoveCases.press);
        yield* Effect.sync(() => board.element().setAttribute('style', `${board.element().getAttribute('style') ?? ''}; direction: rtl`));
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(60, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 40,0 | to 40,0');
    }),
);

it.live(
    'follows a pointer with no press, and stays quiet where the page moves under it',
    Effect.fnUntraced(function* () {
        const { at, recordEvents, pointer, reads } = yield* open(MoveCases.hover);
        yield* pointer(at(100, 100), at(40, 10));
        yield* reads('Reports', 'over 40,10');
        const entered = yield* recordEvents('pointerover');
        window.scrollBy({ top: 30, behavior: 'instant' });
        yield* Effect.promise(() => expect.poll(() => entered().length).toBeGreaterThan(0));
        yield* pointer(at(500, 300));

        yield* reads('Reports', 'over 40,10 | left');
    }),
);

it.live(
    'ends a drag the moment it is disabled, with the pointer at rest',
    Effect.fnUntraced(function* () {
        const { at, clicked, pointer, reads } = yield* open(MoveCases.reach);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(170, 50));
        yield* reads('Reports', 'from 100,50 | by 70,0 | disabled');
        yield* Effect.promise(() => expect.element(board).not.toHaveAttribute('data-dragging'));
        yield* pointer(at(200, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 70,0 | disabled');
        yield* clicked(1);
    }),
);

it.live.each([
    { button: 'middle', state: MoveCases.middle, held: '[MouseMiddle>]', released: '[/MouseMiddle]' },
    { button: 'right', state: MoveCases.right, held: '[MouseRight>]', released: '[/MouseRight]' },
])('drags with the $button button alone', ({ state, held, released }) =>
    Effect.gen(function* () {
        const { at, pointer, reads } = yield* open(state);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50), { keys: '[/MouseLeft]' });
        yield* pointer({ ...at(100, 50), keys: held }, at(130, 60), { keys: released });

        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
    }),
);

it.live(
    'opens no menu over a drag with the right button, and leaves the next one alone',
    Effect.fnUntraced(function* () {
        const { at, recordEvents, pointer, reads } = yield* open(MoveCases.right);
        const menus = yield* recordEvents('contextmenu');
        yield* pointer({ ...at(100, 50), keys: '[MouseRight>]' }, at(130, 60), { keys: '[/MouseRight]' });
        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
        yield* pointer({ coords: { x: 700, y: 600 }, keys: '[MouseRight]' });

        assert.deepStrictEqual(
            menus().map(({ defaultPrevented }) => defaultPrevented),
            [true, false],
        );
    }),
);

it.live(
    'gives the element its touch scrolling back once it ends',
    Effect.fnUntraced(function* () {
        const node = yield* attachElement('div');
        const drags = yield* Effect.forkChild(Stream.runDrain(Move.stream(node, { axis: 'inline' })), { startImmediately: true });
        assert.include(node.style.touchAction, 'pan-y');
        yield* Fiber.interrupt(drags);
        assert.strictEqual(node.style.touchAction, '');
    }),
);

it.live(
    'opens no menu over a drag where the system asks for it at the release, and leaves the next press its menu',
    Effect.fnUntraced(function* () {
        const { at, pointer, reads } = yield* open(MoveCases.right);
        const asks = () => board.element().dispatchEvent(new PointerEvent('contextmenu', { button: 2, bubbles: true, cancelable: true }));
        yield* pointer({ ...at(100, 50), keys: '[MouseRight>]' }, at(130, 60), { keys: '[/MouseRight]' });
        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
        assert.isFalse(asks());
        yield* pointer({ coords: { x: 700, y: 600 }, keys: '[MouseLeft]' });

        assert.isTrue(asks());
    }),
);

it.live(
    'leaves a click made by key after a drag to the page',
    Effect.fnUntraced(function* () {
        const { at, clicked, keyboard, pointer } = yield* open(MoveCases.press);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50), { keys: '[/MouseLeft]' });
        yield* clicked(0);
        page.getByRole('button', { name: 'Rotate sheet' }).element().focus();
        yield* keyboard('{Enter}');

        yield* clicked(1);
    }),
);

it.live(
    'leaves a list where it stands as a row of it is dragged out',
    Effect.fnUntraced(function* () {
        const list = yield* attachElement('div', { innerHTML: '<p style="margin: 0; block-size: 40px">Section</p>'.repeat(9) });
        list.style.cssText = 'position: fixed; inset: 20px auto auto 20px; inline-size: 200px; block-size: 120px; overflow: auto';
        yield* Effect.forkChild(Stream.runDrain(Move.stream(list, {})), { startImmediately: true });
        yield* Effect.promise(() => userEvent.pointer([{ coords: { x: 60, y: 75 }, keys: '[MouseLeft>]' }, { coords: { x: 60, y: 240 } }]));
        yield* Effect.sleep('300 millis');
        const { scrollTop } = list;
        yield* Effect.promise(() => userEvent.pointer([{ keys: '[/MouseLeft]' }]));

        assert.strictEqual(scrollTop, 0);
        assert.notInclude(list.getAttribute('style') ?? '', 'user-select');
    }),
);

it.live(
    'reports nothing and lets the page scroll by touch while disabled',
    Effect.fnUntraced(function* () {
        const { at, clicked, pointer, reads } = yield* open(MoveCases.disabled);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50), { keys: '[/MouseLeft]' });
        yield* clicked(1);

        yield* reads('Reports', '');
        assert.strictEqual(getComputedStyle(board.element()).touchAction, 'auto');
    }),
);
