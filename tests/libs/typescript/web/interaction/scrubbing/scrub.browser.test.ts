import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ScrubCases } from '#/scrubbing/scrub.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('spinbutton', { name: 'Offset' });

const shows = (value: string) => Effect.promise(() => expect.element(field).toHaveTextContent(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'counts a drag from the value at the press and commits it once',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(ScrubCases.offset);
        const at = within(field);
        yield* point({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20));
        yield* shows('12.5');
        yield* point(at(60, 20));
        yield* shows('15');
        yield* reads('Reports', '');
        yield* point({ keys: '[/MouseLeft]' });
        yield* reads('Reports', '10 to 15');
    }),
);

it.live(
    'counts a new pace from where the drag stands',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(ScrubCases.offset);
        const at = within(field);
        yield* point({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20));
        yield* shows('12.5');
        yield* keys('{Shift>}');
        yield* point(at(44, 20));
        yield* shows('17.5');
        yield* keys('{/Shift}');
        yield* point(at(48, 20), { keys: '[/MouseLeft]' });
        yield* reads('Reports', '10 to 18');
    }),
);

it.live(
    'leaves a value written by someone else during a drag',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(ScrubCases.shared);
        const at = within(field);
        yield* point({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20));
        yield* shows('12.5');
        page.getByRole('button', { name: 'Write from elsewhere' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        yield* shows('70');
        yield* Effect.sleep('50 millis');
        yield* point(at(60, 20), { keys: '[/MouseLeft]' });
        yield* point({ ...at(20, 20), keys: '[MouseLeft>]' }, at(24, 20), { keys: '[/MouseLeft]' });
        yield* reads('Reports', '70 to 70.5');
    }),
);

it.live(
    'returns to the value at the press on Escape',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(ScrubCases.offset);
        const at = within(field);
        yield* point({ ...at(20, 20), keys: '[MouseLeft>]' }, at(60, 20));
        yield* shows('15');
        yield* keys('{Escape}');
        yield* reads('Reports', 'back to 10');
        yield* shows('10');
        yield* point({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'steps by arrow, ten times as far with Shift and a tenth with Alt',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ScrubCases.offset);
        yield* keys('{Tab}{ArrowRight}{Shift>}{ArrowUp}{/Shift}{Alt>}{ArrowDown}{/Alt}{End}{Home}');
        yield* reads('Reports', '10 to 10.5 | 10.5 to 15.5 | 15.5 to 15.45 | 15.45 to 100 | 100 to 0');
    }),
);

it.live(
    'pages by the coarse pace of its field, as Shift does',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ScrubCases.coarse);
        yield* keys('{Tab}{PageUp}{Shift>}{ArrowUp}{/Shift}{PageDown}');
        yield* reads('Reports', '10 to 20 | 20 to 30 | 30 to 20');
    }),
);

it.live(
    'grows to the left in right-to-left text',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(ScrubCases.mirrored);
        const at = within(field);
        yield* keys('{Tab}{ArrowLeft}');
        yield* reads('Reports', '10 to 10.5');
        yield* point({ ...at(60, 20), keys: '[MouseLeft>]' }, at(40, 20), { keys: '[/MouseLeft]' });
        yield* reads('Reports', '10 to 10.5 | 10.5 to 13');
    }),
);

it.live(
    'runs upward and past zero on a scale with no limits',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(ScrubCases.open);
        const at = within(field);
        yield* point({ ...at(20, 10), keys: '[MouseLeft>]' }, at(20, 30), { keys: '[/MouseLeft]' });
        yield* reads('Reports', '0 to -5');
    }),
);

it.live(
    'turns with the wheel only while it holds focus, and commits once it rests',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ScrubCases.wheel);
        const turn = Effect.promise(() => userEvent.wheel(field, { delta: { y: -64 } }));
        yield* turn;
        yield* reads('Reports', '');
        yield* keys('{Tab}');
        yield* turn;
        yield* reads('Reports', /^10 to 1[\d.]+$/v);
        yield* Effect.sync(() => Array.makeBy(3, () => field.element().dispatchEvent(new WheelEvent('wheel', { deltaY: -64, bubbles: true, cancelable: true }))));
        yield* reads('Reports', /^10 to (?<rest>1[\d.]+) \| \k<rest> to 1[\d.]+$/v);
    }),
);

it.live(
    'leaves the wheel to the page at the end of its scale',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ScrubCases.lowest);
        yield* keys('{Tab}');
        yield* Effect.promise(() => userEvent.wheel(field, { delta: { y: 120 } }));
        yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(0));
        yield* reads('Reports', '');
    }),
);
