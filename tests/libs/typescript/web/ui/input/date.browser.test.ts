import { expect, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { DateTime, Effect } from 'effect';
import { type Locator, page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { DateCases } from '#/input/date.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const box = (name: string) => page.getByRole('textbox', { name, exact: true });

const button = (name: string) => page.getByRole('button', { name });

const dayButton = (day: string, locale: string) => button(DateTime.formatUtc(DateTime.makeUnsafe(day), { locale, weekday: 'long', year: 'numeric', month: 'long', day: 'numeric' }));

const press = (target: Locator) => Effect.promise(() => userEvent.click(target));

const type = (name: string, text: string) => Effect.promise(() => userEvent.fill(box(name), text));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'moves a meeting to another day by keys and keeps its time in the zone of the place',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus, expectStatus, container } = yield* openCase(DateCases.english);
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveValue('25/12/2026'));
        yield* press(button('Open calendar'));
        yield* expectFocus(dayButton('2026-12-25', 'en-GB'));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* keyboard('{ArrowRight}');
        yield* Effect.promise(() => expect.element(dayButton('2026-12-26', 'en-GB')).toHaveAccessibleDescription('Fully booked'));
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', '2026-12-24T21:00:00.000Z');
        yield* keyboard('{ArrowRight}{Enter}');
        yield* expectStatus('Value', '2026-12-26T21:00:00.000Z');
        yield* expectFocus(button('Open calendar'));
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveValue('27/12/2026'));
    }),
);

it.live(
    'reads a date of the Persian calendar in Persian digits, and says how to write one it cannot read',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(DateCases.persian);
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveValue('۱۴۰۵/۱۰/۰۴'));
        yield* type('Meets', '۱۴۰۵/۱۲/۲۹');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', '2027-03-19T21:00:00.000Z');
        yield* type('Meets', '۱۴۰۵/۱۲/۳۰');
        yield* keyboard('{Tab}');
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveAccessibleDescription(/سال\/ماه\/روز/v));
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveValue('۱۴۰۵/۱۲/۳۰'));
        yield* expectStatus('Value', '2027-03-19T21:00:00.000Z');
        yield* press(button('باز کردن تقویم'));
        yield* Effect.promise(() => expect.element(page.getByRole('heading', { name: 'اسفند', exact: false })).toBeVisible());

        expect(
            page
                .getByRole('columnheader')
                .elements()
                .map(({ textContent }) => textContent),
        ).toStrictEqual(['ش', 'ی', 'د', 'س', 'چ', 'پ', 'ج']);
    }),
);

it.live(
    'takes a preset, a typed time beside the day, and an emptied date as none',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(DateCases.timed);
        yield* press(button('Open calendar'));
        yield* press(button('New Year'));
        yield* expectStatus('Value', '2026-12-31T21:00:00.000Z');
        yield* type('Time', '09:15');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', '2027-01-01T05:45:00.000Z');
        yield* type('Meets', '');
        yield* keyboard('{Tab}');
        yield* expectStatus('Value', 'none');
    }),
);

it.live(
    'lets a stay end on the morning of a taken night, never begin or pass over one, and puts typed days in order',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(DateCases.stay);
        yield* type('Start', '12/24/2026');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', '2026-12-22 to 2026-12-24');
        yield* type('End', '12/30/2026');
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(page.getByText('Fully booked')).toBeVisible());
        yield* expectStatus('Value', '2026-12-22 to 2026-12-24');
        yield* press(button('Open calendar'));
        yield* Effect.promise(() => userEvent.click(dayButton('2026-12-26', 'en-US'), { force: true }));
        yield* press(dayButton('2026-12-27', 'en-US'));
        yield* Effect.promise(() => userEvent.click(dayButton('2026-12-30', 'en-US'), { force: true }));
        yield* press(dayButton('2026-12-29', 'en-US'));
        yield* expectStatus('Value', '2026-12-27 to 2026-12-29');
    }),
);

it.live(
    'opens the calendar at the day just typed',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(DateCases.english);
        yield* type('Meets', '05/02/2027');
        yield* keyboard('{Alt>}{ArrowDown}{/Alt}');
        yield* expectStatus('Value', '2027-02-04T21:00:00.000Z');
        yield* Effect.promise(() => expect.element(page.getByRole('heading', { name: 'February 2027' })).toBeVisible());
    }),
);

it.live(
    'refuses a typed day that is taken or past the last one, and says why',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(DateCases.english);
        yield* type('Meets', '26/12/2026');
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveAccessibleDescription('Fully booked'));
        yield* type('Meets', '01/01/2028');
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(box('Meets')).toHaveAccessibleDescription('Choose 31/12/2027 or earlier'));
        yield* expectStatus('Value', '2026-12-24T21:00:00.000Z');
    }),
);

it.live(
    'outlines the days of a range that is not chosen yet in forced colors',
    Effect.fnUntraced(function* () {
        yield* openCase(DateCases.stay);
        yield* emulateMedia({ forcedColors: 'active' });
        yield* press(button('Open calendar'));
        yield* press(dayButton('2026-12-27', 'en-US'));
        yield* Effect.promise(() => userEvent.hover(dayButton('2026-12-28', 'en-US')));
        yield* Effect.promise(() => expect.poll(() => getComputedStyle(dayButton('2026-12-28', 'en-US').element()).outlineStyle).toBe('solid'));
    }),
);
