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
        const { container, keyboard, expectStatus } = yield* openCase(NumberCases.steps);
        yield* Effect.promise(() => userEvent.click(field));
        yield* keyboard('۱۹٫۵');
        yield* expectStatus('Value', '19.5');
        yield* expectStatus('Reports', '');
        yield* keyboard('{Enter}');
        yield* expectStatus('Reports', '19.5');
        yield* press('افزایش');
        yield* expectStatus('Reports', '19.5 | 20');
        yield* shows('۲۰');
        yield* keyboard('{ArrowUp}{ArrowDown}{Tab}');
        yield* expectStatus('Reports', '19.5 | 20 | 19.5');
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live(
    'keeps a typed number to itself until its end where the caller hears the end alone, and empties by its button',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, expectFocus } = yield* openCase(NumberCases.uncontrolled);
        yield* Effect.promise(() => userEvent.click(field));
        yield* keyboard('7');
        yield* expectStatus('Value', 'none');
        yield* keyboard('.5{Enter}');
        yield* expectStatus('Value', '7.5');
        yield* keyboard('{Tab}');
        yield* expectStatus('Reports', '7.5');
        yield* press('Clear');
        yield* expectStatus('Reports', '7.5 | cleared');
        yield* shows('');
        yield* Effect.promise(() => userEvent.click(field));
        yield* keyboard('90{Tab}');
        yield* expectStatus('Value', '20');
        yield* Effect.promise(() => userEvent.click(field));
        yield* expectFocus(field);
        yield* Effect.promise(() => userEvent.fill(field, '.'));
        yield* keyboard('{Tab}');
        yield* Effect.promise(() => expect.element(field).toHaveAccessibleDescription('“.” is not a number'));
        yield* expectStatus('Value', '20');
        yield* focusButton('Clear');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', 'none');
        yield* shows('');
        yield* expectFocus(field);
    }),
);
