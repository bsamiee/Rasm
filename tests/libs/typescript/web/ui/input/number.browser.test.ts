import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { NumberCases } from '#/input/number.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('textbox', { name: 'Radius px' });

const focusButton = (name: string) =>
    Effect.sync(() => {
        HTMLElement.prototype.focus.call(page.getByRole('button', { name }).element());
    });

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const shows = (text: string) => Effect.promise(() => expect.element(field).toHaveValue(text));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reads and writes the digits of a Persian page, steps within its scale, and ends each edit once',
    Effect.fnUntraced(function* () {
        const { container, keys, reads } = yield* openCase(NumberCases.steps);
        yield* Effect.promise(() => userEvent.click(field));
        yield* keys('۱۹٫۵');
        yield* reads('Value', '19.5');
        yield* reads('Reports', '');
        yield* keys('{Enter}');
        yield* reads('Reports', '19.5');
        yield* press('افزایش');
        yield* reads('Reports', '19.5 | 20');
        yield* shows('۲۰');
        yield* keys('{ArrowUp}{ArrowDown}{Tab}');
        yield* reads('Reports', '19.5 | 20 | 19.5');
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live(
    'keeps a typed number to itself until its end where the caller hears the end alone, and empties by its button',
    Effect.fnUntraced(function* () {
        const { keys, reads, focused } = yield* openCase(NumberCases.uncontrolled);
        yield* Effect.promise(() => userEvent.click(field));
        yield* keys('7');
        yield* reads('Value', 'none');
        yield* keys('.5{Enter}');
        yield* reads('Value', '7.5');
        yield* keys('{Tab}');
        yield* reads('Reports', '7.5');
        yield* press('Clear');
        yield* reads('Reports', '7.5 | cleared');
        yield* shows('');
        yield* Effect.promise(() => userEvent.click(field));
        yield* keys('90{Tab}');
        yield* reads('Value', '20');
        yield* Effect.promise(() => userEvent.click(field));
        yield* focused(field);
        yield* Effect.promise(() => userEvent.fill(field, '.'));
        yield* keys('{Tab}');
        yield* Effect.promise(() => expect.element(field).toHaveAccessibleDescription('“.” is not a number'));
        yield* reads('Value', '20');
        yield* focusButton('Clear');
        yield* keys('{Enter}');
        yield* reads('Value', 'none');
        yield* shows('');
        yield* focused(field);
    }),
);
