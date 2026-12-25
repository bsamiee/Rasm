import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Number, Record } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { DrawingListCases } from '#/selection/drawing-list.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const canvas = page.getByTestId('canvas');

const press = (name: string, modifiers: readonly ('Shift' | 'Control' | 'Meta')[] = []) => Effect.promise(() => userEvent.click(page.getByRole('option', { name }), { modifiers: [...modifiers] }));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'selects by press with Shift and Ctrl, and by arrow with Shift',
    Effect.fnUntraced(function* () {
        const { keyboard, mod, expectStatus } = yield* openCase(DrawingListCases.short);
        yield* press('Section');
        yield* expectStatus('Reports', 'Section');
        yield* press('Schedule', ['Shift']);
        yield* expectStatus('Reports', 'Section Elevation Detail Schedule');
        yield* press('Detail', ['Shift']);
        yield* expectStatus('Reports', 'Section Elevation Detail');
        yield* press('Elevation', [mod]);
        yield* expectStatus('Reports', 'Section Detail');
        yield* press('Plan');
        yield* keyboard('{Shift>}{ArrowDown}{ArrowDown}{ArrowUp}{/Shift}');
        yield* expectStatus('Reports', 'Plan Section');
        yield* keyboard('{ArrowDown}');
        yield* expectStatus('Reports', 'Elevation');
    }),
);

it.live(
    'takes every row on Ctrl with A and none on Escape',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus } = yield* openCase(DrawingListCases.short);
        yield* press('Section');
        yield* pressShortcut('a');
        yield* expectStatus('Reports', 'Plan Section Elevation Detail Schedule');
        yield* keyboard('{Escape}');
        yield* expectStatus('Reports', '');
    }),
);

it.live(
    'selects the rows a box crosses, gives back those it leaves, and adds to them with Shift',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(DrawingListCases.short);
        const at = coordsIn(canvas);
        yield* pointer({ ...at(300, 200), keys: '[MouseLeft>]' }, at(100, 40));
        yield* expectStatus('Reports', 'Section Elevation Detail Schedule');
        yield* pointer(at(100, 110));
        yield* expectStatus('Reports', 'Detail Schedule');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* Effect.promise(() => userEvent.keyboard('{Shift>}'));
        yield* pointer({ ...at(300, 5), keys: '[MouseLeft>]' }, at(100, 90));
        yield* expectStatus('Reports', 'Plan Section Elevation Detail Schedule');
        yield* pointer(at(100, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'Plan Detail Schedule');
        yield* Effect.promise(() => userEvent.keyboard('{/Shift}{Control>}'));
        yield* pointer({ ...at(300, 5), keys: '[MouseLeft>]' }, at(100, 50), at(100, 52), { keys: '[/MouseLeft]' });
        yield* Effect.promise(() => userEvent.keyboard('{/Control}'));
        yield* expectStatus('Reports', 'Section Detail Schedule');
        yield* Effect.promise(() => expect.poll(() => canvas.element().getAttribute('style')).not.toContain('--marquee'));
    }),
);

it.live(
    'leaves a drag that starts in a field to the text of the field',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(DrawingListCases.short);
        yield* press('Plan');
        yield* pointer({ ...coordsIn(page.getByRole('textbox', { name: 'Note' }))(40, 8), keys: '[MouseLeft>]' }, coordsIn(canvas)(100, 40), coordsIn(canvas)(100, 60));
        assert.notInclude(canvas.element().getAttribute('style'), '--marquee');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'Plan');
    }),
);

it.live(
    'draws its box under the pointer in a turned and scaled plane, and selects the rows it crosses there',
    Effect.fnUntraced(function* () {
        const { container, pointer, expectStatus } = yield* openCase(DrawingListCases.turned);
        const { left, top } = container.getBoundingClientRect();
        const plane = new DOMMatrix().translate(left, top).rotate(20).scale(0.7);
        const at = (x: number, y: number) => {
            const held = plane.transformPoint({ x, y });
            return { coords: { x: held.x, y: held.y } };
        };
        yield* pointer({ ...at(300, 70), keys: '[MouseLeft>]' }, at(200, 90), at(100, 110));
        yield* expectStatus('Reports', 'Elevation Detail');
        const { style } = document.querySelector<HTMLElement>('[data-testid="canvas"]') ?? container;
        const away = Record.map({ x: 100, y: 70, width: 200, height: 40 }, (length, name) => Math.abs(globalThis.Number.parseFloat(style.getPropertyValue(`--marquee-${name}`)) - length));
        assert.isBelow(Number.ReducerMax.combineAll(Record.values(away)), 3);
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'puts the selection back on Escape',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(DrawingListCases.short);
        const at = coordsIn(canvas);
        yield* press('Plan');
        yield* pointer({ ...at(300, 200), keys: '[MouseLeft>]' }, at(100, 110));
        yield* expectStatus('Reports', 'Detail Schedule');
        yield* keyboard('{Escape}');
        yield* expectStatus('Reports', 'Plan');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'Plan');
    }),
);

it.live(
    'scrolls near the edge and keeps the first corner in the content',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(DrawingListCases.scrolling);
        const at = coordsIn(canvas);
        yield* pointer({ ...at(300, 5), keys: '[MouseLeft>]' }, at(100, 60), at(100, 158));
        const { scrollHeight, clientHeight } = canvas.element();
        yield* Effect.promise(() => expect.poll(() => canvas.element().scrollTop, { timeout: 20_000 }).toBeCloseTo(scrollHeight - clientHeight, 0));
        yield* expectStatus('Reports', Array.makeBy(20, (index) => `A-${index + 101}`).join(' '));
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);
