import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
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
        yield* reads('Reports', 'set 15');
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
        yield* reads('Reports', 'set 10.5 | set 15.5 | set 15.45 | set 100 | set 0');
    }),
);

it.live(
    'grows to the left in right-to-left text',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(ScrubCases.mirrored);
        const at = within(field);
        yield* keys('{Tab}{ArrowLeft}');
        yield* reads('Reports', 'set 10.5');
        yield* point({ ...at(60, 20), keys: '[MouseLeft>]' }, at(40, 20), { keys: '[/MouseLeft]' });
        yield* reads('Reports', 'set 10.5 | set 13');
    }),
);

it.live(
    'runs upward and past zero on a scale with no limits',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(ScrubCases.open);
        const at = within(field);
        yield* point({ ...at(20, 10), keys: '[MouseLeft>]' }, at(20, 30), { keys: '[/MouseLeft]' });
        yield* reads('Reports', 'set -5');
    }),
);

it.live(
    'turns with the wheel only while it holds focus',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ScrubCases.wheel);
        const turn = Effect.promise(() => userEvent.wheel(field, { delta: { y: -64 } }));
        yield* turn;
        yield* reads('Reports', '');
        yield* keys('{Tab}');
        yield* turn;
        yield* reads('Reports', /set 1[1-4]/v);
    }),
);
