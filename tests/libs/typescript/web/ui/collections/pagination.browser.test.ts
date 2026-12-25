import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Struct } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { PaginationCases } from '#/collections/pagination.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const measureLeft = (name: string) => page.getByRole('button', { name, exact: true }).element().getBoundingClientRect().left;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Struct.keys(PaginationCases))(
    'has no accessibility finding for %s',
    Effect.fnUntraced(function* (name) {
        const { container } = yield* openCase(PaginationCases[name]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect(
    'keeps its arrows in place and its focus on the button pressed, to the last page and no further',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(PaginationCases.middle);
        const nextLeft = measureLeft('Next page');
        yield* press('Page 7');

        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Page 7' })).toHaveAttribute('aria-current', 'page'));

        expect(measureLeft('Next page')).toBe(nextLeft);

        yield* expectFocus(page.getByRole('button', { name: 'Page 7' }));

        yield* press('Page 12');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Next page' })).toHaveAttribute('aria-disabled', 'true'));

        expect(measureLeft('Next page')).toBe(nextLeft);

        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Next page' }), { force: true }));
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Page 12' })).toHaveAttribute('aria-current', 'page'));
    }),
);

it.effect(
    'says where a reader stands in place of the numbers where they lack the room',
    Effect.fnUntraced(function* () {
        yield* openCase(PaginationCases.narrow);
        yield* Effect.promise(() => expect.element(page.getByText('6 of 12')).toBeVisible());

        expect(page.getByRole('button', { name: 'Page 6' }).query()).toBeNull();

        yield* press('Next page');
        yield* Effect.promise(() => expect.element(page.getByText('7 of 12')).toBeVisible());
    }),
);

it.effect(
    'reads from the right in Persian, in its own digits',
    Effect.fnUntraced(function* () {
        yield* openCase(PaginationCases.persian);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'صفحه ۶' }).getByText('۶', { exact: true })).toBeVisible());

        expect(measureLeft('صفحه بعدی')).toBeLessThan(measureLeft('صفحه قبلی'));
    }),
);
