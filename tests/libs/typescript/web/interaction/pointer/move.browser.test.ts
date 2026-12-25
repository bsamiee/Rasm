import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { MoveCases } from '#/pointer/move.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const board = page.getByTestId('board');

const open = Effect.fnUntraced(function* (state: (typeof MoveCases)[keyof typeof MoveCases]) {
    const { within, reads, ...rest } = yield* openCase(state);
    return { ...rest, at: within(board), reads, clicked: (count: number) => reads('Clicks', `${count}`) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports the first move of a drag pressed, moved and released at once, and takes its click',
    Effect.fnUntraced(function* () {
        const { at, clicked, point, reads } = yield* open(MoveCases.press);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(130, 60), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
        yield* clicked(0);
    }),
);

it.live(
    'leaves a press that travels less than its threshold to the click',
    Effect.fnUntraced(function* () {
        const { at, clicked, point, reads } = yield* open(MoveCases.threshold);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(103, 50), { keys: '[/MouseLeft]' });
        yield* clicked(1);
        yield* reads('Reports', '');
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(103, 50), at(140, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 40,0 | to 40,0');
        yield* clicked(1);
    }),
);

it.live(
    'keeps reporting outside the element until the release',
    Effect.fnUntraced(function* () {
        const { at, point, reads } = yield* open(MoveCases.press);
        yield* point({ ...at(390, 100), keys: '[MouseLeft>]' }, at(600, 260));
        yield* Effect.promise(() => expect.element(board).toHaveAttribute('data-moving'));
        yield* point({ keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 390,100 | by 210,160 | to 210,160');
        yield* Effect.promise(() => expect.element(board).not.toHaveAttribute('data-moving'));
    }),
);

it.live(
    'measures along right-to-left text from the right edge',
    Effect.fnUntraced(function* () {
        const { at, point, reads } = yield* open(MoveCases.mirrored);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(60, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 40,0 | to 40,0');
    }),
);

it.live(
    'ends a drag on Escape and keeps its later release from clicking',
    Effect.fnUntraced(function* () {
        const { at, clicked, keys, point, reads } = yield* open(MoveCases.press);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50));
        yield* reads('Reports', 'from 100,50 | by 40,0');
        yield* keys('{Escape}');
        yield* point(at(180, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 40,0 | escape');
        yield* clicked(0);
    }),
);

it.live(
    'leaves a control inside to its own press',
    Effect.fnUntraced(function* () {
        const { at, clicked, point, reads } = yield* open(MoveCases.threshold);
        const { left, top } = page.getByRole('button', { name: 'Rotate sheet' }).element().getBoundingClientRect();
        const from = { x: left + 8, y: top + 8 };
        yield* point({ coords: from, keys: '[MouseLeft>]' }, { coords: { x: from.x + 40, y: from.y } }, { keys: '[/MouseLeft]' });
        yield* clicked(1);
        yield* point(at(200, 150));

        yield* reads('Reports', '');
    }),
);

it.live(
    'follows a pointer with no press, and stays quiet where the page moves under it',
    Effect.fnUntraced(function* () {
        const { at, point, reads } = yield* open(MoveCases.hover);
        yield* point(at(100, 100), at(120, 100));
        yield* reads('Reports', 'over 120,100');
        window.scrollBy({ top: 30, behavior: 'instant' });
        yield* Effect.sleep('100 millis');
        yield* reads('Reports', 'over 120,100');
        yield* point(at(500, 300));

        yield* reads('Reports', 'over 120,100 | left');
    }),
);

it.live(
    'ends a drag the moment it is disabled, with the pointer at rest',
    Effect.fnUntraced(function* () {
        const { at, clicked, point, reads } = yield* open(MoveCases.reach);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(170, 50));
        yield* reads('Reports', 'from 100,50 | by 70,0 | disabled');
        yield* Effect.promise(() => expect.element(board).not.toHaveAttribute('data-moving'));
        yield* point(at(200, 50), { keys: '[/MouseLeft]' });

        yield* reads('Reports', 'from 100,50 | by 70,0 | disabled');
        yield* clicked(1);
    }),
);

it.live.each([
    { button: 'middle', state: MoveCases.middle, held: '[MouseMiddle>]', released: '[/MouseMiddle]' },
    { button: 'right', state: MoveCases.right, held: '[MouseRight>]', released: '[/MouseRight]' },
])('drags with the $button button alone', ({ state, held, released }) =>
    Effect.gen(function* () {
        const { at, point, reads } = yield* open(state);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50), { keys: '[/MouseLeft]' });
        yield* point({ ...at(100, 50), keys: held }, at(130, 60), { keys: released });

        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
    }),
);

it.live(
    'opens no menu over a drag with the right button, and leaves the next one alone',
    Effect.fnUntraced(function* () {
        const { at, heard, point, reads } = yield* open(MoveCases.right);
        const menus = yield* heard('contextmenu');
        yield* point({ ...at(100, 50), keys: '[MouseRight>]' }, at(130, 60), { keys: '[/MouseRight]' });
        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
        yield* point({ coords: { x: 700, y: 600 }, keys: '[MouseRight]' });

        assert.deepStrictEqual(
            menus().map(({ defaultPrevented }) => defaultPrevented),
            [true, false],
        );
    }),
);

it.live(
    'opens no menu over a drag where the system asks for it at the release, and leaves the next press its menu',
    Effect.fnUntraced(function* () {
        const { at, point, reads } = yield* open(MoveCases.right);
        const asks = () => board.element().dispatchEvent(new PointerEvent('contextmenu', { button: 2, bubbles: true, cancelable: true }));
        yield* point({ ...at(100, 50), keys: '[MouseRight>]' }, at(130, 60), { keys: '[/MouseRight]' });
        yield* reads('Reports', 'from 100,50 | by 30,10 | to 30,10');
        assert.isFalse(asks());
        yield* point({ coords: { x: 700, y: 600 }, keys: '[MouseLeft]' });

        assert.isTrue(asks());
    }),
);

it.live(
    'leaves a click made by key after a drag to the page',
    Effect.fnUntraced(function* () {
        const { at, clicked, keys, point } = yield* open(MoveCases.press);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50), { keys: '[/MouseLeft]' });
        yield* clicked(0);
        page.getByRole('button', { name: 'Rotate sheet' }).element().focus();
        yield* keys('{Enter}');

        yield* clicked(1);
    }),
);

it.live(
    'reports nothing and lets the page scroll by touch while disabled',
    Effect.fnUntraced(function* () {
        const { at, clicked, point, reads } = yield* open(MoveCases.disabled);
        yield* point({ ...at(100, 50), keys: '[MouseLeft>]' }, at(140, 50), { keys: '[/MouseLeft]' });
        yield* clicked(1);

        yield* reads('Reports', '');
        assert.strictEqual(getComputedStyle(board.element()).touchAction, 'auto');
    }),
);
