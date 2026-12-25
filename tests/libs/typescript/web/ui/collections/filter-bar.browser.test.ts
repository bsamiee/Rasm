import '@rasm/web-ui/styles/ui.css';
import 'virtual:@rasm/web-ui/theme.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { FilterBarCases } from '#/collections/filter-bar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const requests = (text: string) => Effect.promise(() => expect.element(page.getByLabelText('Request')).toHaveTextContent(text));

const press = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { receiver: 'its caller', state: FilterBarCases.empty },
    { receiver: 'the collection around it', state: FilterBarCases.shared },
])(
    'adds a condition from a field, an operator and its values, tells $receiver, and gives focus back',
    Effect.fnUntraced(function* ({ state }) {
        yield* openCase(state);
        yield* press('Add filter');
        yield* Effect.promise(() => page.getByLabelText('Field').selectOptions('phase'));
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Built' }).click());
        yield* press('Apply');

        yield* requests('{"phase":["built"]}');
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Phase is Built' })).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Add filter' })).toHaveFocus());
        yield* press('Add filter');
        yield* Effect.promise(() => page.getByLabelText('Field').selectOptions('area'));
        yield* Effect.promise(() => page.getByLabelText('From').fill('1200'));
        yield* press('Apply');

        yield* requests('{"phase":["built"],"area":{"gte":1200}}');
    }),
);

it.effect(
    'says each condition in words, changes, pauses and removes it',
    Effect.fnUntraced(function* () {
        yield* openCase(FilterBarCases.filled);
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Phase is Design or Built' })).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Opened from Mar 1, 2026' })).toBeVisible());
        yield* requests('[{"phase":["design","built"]},{"area":{"gte":1200,"lte":1500}},{"area":{"not":[null]}}]');
        yield* press('Area from 1,200 to 1,500');
        yield* Effect.promise(() => expect.element(page.getByLabelText('From')).toHaveValue(1200));
        yield* Effect.promise(() => page.getByLabelText('To').fill(''));
        yield* press('Apply');
        yield* press('Pause “Phase is Design or Built”');
        yield* press('Pause “Opened from Mar 1, 2026”');
        yield* press('Remove “Area is not empty”');

        yield* requests('[{"area":{"gte":1200}},{"opened":{"gte":"2026-03-01T00:00:00.000Z"}}]');
    }),
);

it.effect(
    'leaves a condition as it was once Escape closes its editor',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(FilterBarCases.filled);
        const before = page.getByLabelText('Request').element().textContent;
        yield* press('Phase is Design or Built');
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Built' }).click());
        yield* keyboard('{Escape}');

        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
        assert.strictEqual(page.getByLabelText('Request').element().textContent, before);
    }),
);

it.effect(
    'speaks the language and digits of the page',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(FilterBarCases.persian);

        assert.include(container.textContent, 'Area از ۱٬۲۰۰ تا ۱٬۵۰۰');
    }),
);
