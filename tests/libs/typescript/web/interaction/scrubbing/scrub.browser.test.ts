import { expect, it } from '@effect/vitest';
import { actWhenDrawn } from '@rasm/testing/web/act-when-drawn';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';
import { ScrubCases } from '#/scrubbing/scrub.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('spinbutton', { name: 'Offset' });

const shows = (value: string) => Effect.promise(() => expect.element(field).toHaveTextContent(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'counts a drag from the value at the press and commits it once',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.offset);
        const at = coordsIn(field);
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20));
        yield* shows('12.5');
        yield* pointer(at(60, 20));
        yield* shows('15');
        yield* expectStatus('Reports', '');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '10 to 15');
    }),
);

it.live(
    'counts a new pace from where the drag stands',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.offset);
        const at = coordsIn(field);
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20));
        yield* shows('12.5');
        yield* keyboard('{Shift>}');
        yield* pointer(at(44, 20));
        yield* shows('17.5');
        yield* keyboard('{/Shift}');
        yield* pointer(at(48, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '10 to 18');
    }),
);

it.live(
    'leaves a value written by someone else during a drag',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.shared);
        const at = coordsIn(field);
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20));
        yield* shows('12.5');
        page.getByRole('button', { name: 'Write from elsewhere' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        yield* shows('70');
        yield* pointer(at(60, 20), { keys: '[/MouseLeft]' });
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(24, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '70 to 70.5');
    }),
);

it.live(
    'returns to the value at the press on Escape',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.offset);
        const at = coordsIn(field);
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(60, 20));
        yield* shows('15');
        yield* keyboard('{Escape}');
        yield* expectStatus('Reports', 'back to 10');
        yield* shows('10');
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'steps by arrow, ten times as far with Shift and a tenth with Alt',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ScrubCases.offset);
        yield* keyboard('{Tab}{ArrowRight}{Shift>}{ArrowUp}{/Shift}{Alt>}{ArrowDown}{/Alt}{End}{PageDown}{Home}');
        yield* expectStatus('Reports', '10 to 10.5 | 10.5 to 15.5 | 15.5 to 15.45 | 15.45 to 100 | 100 to 95 | 95 to 0');
    }),
);

it.live(
    'pages by the coarse pace of its field, as Shift does',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ScrubCases.coarse);
        yield* keyboard('{Tab}{PageUp}{Shift>}{ArrowUp}{/Shift}{PageDown}');
        yield* expectStatus('Reports', '10 to 20 | 20 to 30 | 30 to 20');
    }),
);

it.live(
    'grows to the left in right-to-left text',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.mirrored);
        const at = coordsIn(field);
        yield* keyboard('{Tab}{ArrowLeft}');
        yield* expectStatus('Reports', '10 to 10.5');
        yield* pointer({ ...at(60, 20), keys: '[MouseLeft>]' }, at(40, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '10 to 10.5 | 10.5 to 13');
    }),
);

it.live(
    'runs upward and past zero on a scale with no limits',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.open);
        const at = coordsIn(field);
        yield* pointer({ ...at(20, 10), keys: '[MouseLeft>]' }, at(20, 30), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '0 to -5');
    }),
);

it.live(
    'turns with the wheel while it holds focus, and commits once it rests',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ScrubCases.wheel);
        yield* keyboard('{Tab}');
        yield* Effect.promise(() => userEvent.wheel(field, { delta: { y: -64 } }));
        yield* expectStatus('Reports', /^10 to 1[\d.]+$/v);
        yield* Effect.sync(() => Array.makeBy(3, () => field.element().dispatchEvent(new WheelEvent('wheel', { deltaY: -64, bubbles: true, cancelable: true }))));
        yield* expectStatus('Reports', /^10 to (?<rest>1[\d.]+) \| \k<rest> to 1[\d.]+$/v);
    }),
);

it.live.each([
    { where: 'without focus', state: 'wheel' as const, first: '{Shift}' },
    { where: 'at the end of its scale', state: 'lowest' as const, first: '{Tab}' },
])('leaves the wheel to the page $where', ({ state, first }) =>
    Effect.gen(function* () {
        const { keyboard, expectStatus } = yield* openCase(ScrubCases[state]);
        yield* keyboard(first);
        yield* Effect.promise(() => userEvent.wheel(field, { delta: { y: 120 } }));
        yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(0));
        yield* expectStatus('Reports', '');
    }),
);

it.live(
    'leaves a wheel across its own axis to the page, and moves its ruler with the hand',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases.ruler);
        const at = coordsIn(field);
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '10 to 7.5');
        field.element().dispatchEvent(new WheelEvent('wheel', { deltaX: 40, bubbles: true, cancelable: true }));
        yield* expectStatus('Reports', '10 to 7.5 | 7.5 to 8.5');
        yield* Effect.promise(() => userEvent.wheel(field, { delta: { y: 120 } }));
        yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(0));
        yield* expectStatus('Reports', '10 to 7.5 | 7.5 to 8.5');
    }),
);

it.live(
    'takes its keys inside a shadow root',
    Effect.fnUntraced(function* () {
        const host = yield* attachElement('div');
        const inside = document.createElement('main');
        host.attachShadow({ mode: 'open' }).append(inside);
        yield* BrowserCase.mount(ScrubCases.offset, inside);
        yield* Effect.promise(() => userEvent.keyboard('{Tab}{ArrowRight}'));
        yield* shows('10.5');
    }),
);

it.live.each([
    { state: 'plane' as const, drag: '30,40 to 35,43', keyed: '35,43 to 36,43 | 36,43 to 36,53 | 36,53 to 0,53' },
    { state: 'mirroredPlane' as const, drag: '30,40 to 25,43', keyed: '25,43 to 24,43 | 24,43 to 24,53 | 24,53 to 0,53' },
])('moves two values as one edit on the $state', ({ state, drag, keyed }) =>
    Effect.gen(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(ScrubCases[state]);
        const at = coordsIn(page.getByRole('group', { name: 'Focal point' }));
        yield* pointer({ ...at(80, 60), keys: '[MouseLeft>]' }, at(120, 20));
        yield* keyboard('{Escape}');
        yield* expectStatus('Reports', 'back to 30,40');
        yield* pointer({ keys: '[/MouseLeft]' }, { ...at(80, 60), keys: '[MouseLeft>]' }, at(100, 48), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', `back to 30,40 | ${drag}`);
        yield* keyboard('{ArrowRight}{PageUp}{Home}');
        yield* expectStatus('Reports', `back to 30,40 | ${drag} | ${keyed}`);
    }),
);

it.live(
    'steps by an arrow pressed as the field appears',
    Effect.fnUntraced(function* () {
        yield* actWhenDrawn('[role="spinbutton"]', (element) => {
            element.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowUp', bubbles: true, cancelable: true, composed: true }));
        });
        const { expectStatus } = yield* openCase(ScrubCases.offset);
        yield* expectStatus('Reports', '10 to 10.5');
    }),
);
