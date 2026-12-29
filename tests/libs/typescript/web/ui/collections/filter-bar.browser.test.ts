import '@rasm/web-ui/styles/ui.css';
import 'virtual:@rasm/web-ui/theme.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { DateTime, Effect } from 'effect';
import { page } from 'vitest/browser';
import { FilterBarCases } from '#/collections/filter-bar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const requests = (text: string) => Effect.promise(() => expect.element(page.getByLabelText('Request')).toHaveTextContent(text));

const box = (name: string) => page.getByRole('textbox', { name, exact: true });

const choose = (name: string, option: string) => Effect.promise(() => page.getByRole('combobox', { name }).click()).pipe(Effect.andThen(Effect.promise(() => page.getByRole('option', { name: option, exact: true }).click())));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { receiver: 'its caller', state: FilterBarCases.empty },
    { receiver: 'the collection around it', state: FilterBarCases.shared },
])(
    'adds a condition from a field, an operator and its values, tells $receiver, and gives focus back',
    Effect.fnUntraced(function* ({ state }) {
        const { pressButton } = yield* openCase(state);
        yield* pressButton('Add filter');
        yield* choose('Field', 'Phase');
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Built' }).click());
        yield* pressButton('Apply');

        yield* requests('{"phase":["built"]}');
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Phase is Built' })).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Add filter' })).toHaveFocus());
        yield* pressButton('Add filter');
        yield* choose('Field', 'Area');
        yield* Effect.promise(() => box('From').fill('1200'));
        yield* pressButton('Apply');

        yield* requests('{"phase":["built"],"area":{"gte":1200}}');
    }),
);

it.effect(
    'says each condition in words, changes, pauses and removes it',
    Effect.fnUntraced(function* () {
        const { pressButton } = yield* openCase(FilterBarCases.filled);
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Phase is Design or Built' })).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Opened from Mar 1, 2026' })).toBeVisible());
        yield* requests('[{"phase":["design","built"]},{"area":{"gte":1200,"lte":1500}},{"area":{"not":[null]}}]');
        yield* pressButton('Area from 1,200 to 1,500');
        yield* Effect.promise(() => expect.element(box('From')).toHaveValue('1,200'));
        yield* Effect.promise(() => box('To').fill(''));
        yield* pressButton('Apply');
        yield* pressButton('Pause “Phase is Design or Built”');
        yield* pressButton('Pause “Opened from Mar 1, 2026”');
        yield* pressButton('Remove “Area is not empty”');

        yield* requests('[{"area":{"gte":1200}},{"opened":{"gte":"2026-03-01T00:00:00.000Z"}}]');
    }),
);

it.effect(
    'leaves a condition as it was once Escape closes its editor',
    Effect.fnUntraced(function* () {
        const { keyboard, pressButton } = yield* openCase(FilterBarCases.filled);
        const before = page.getByLabelText('Request').element().textContent;
        yield* pressButton('Phase is Design or Built');
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Built' }).click());
        yield* keyboard('{Escape}');

        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
        assert.strictEqual(page.getByLabelText('Request').element().textContent, before);
    }),
);

it.effect(
    'takes a day from the Persian calendar and numbers in Persian digits, and says both in Persian',
    Effect.fnUntraced(function* () {
        const { pressButton } = yield* openCase(FilterBarCases.persian);
        yield* pressButton(/^Opened از ۱۰ اسفند ۱۴۰۴/v);
        yield* Effect.promise(() => expect.element(box('از')).toHaveValue('۱۴۰۴/۱۲/۱۰'));
        yield* Effect.promise(() => page.getByRole('button', { name: 'باز کردن تقویم' }).first().click());
        yield* pressButton(DateTime.formatUtc(DateTime.makeUnsafe('2026-03-06'), { locale: 'fa', weekday: 'long', year: 'numeric', month: 'long', day: 'numeric' }));
        yield* Effect.promise(() => box('تا').fill('۱۴۰۵/۰۱/۰۱'));
        yield* pressButton('اعمال');
        yield* pressButton('Area از ۱٬۲۰۰ تا ۱٬۵۰۰');
        yield* Effect.promise(() => box('از').fill('۱۳۰۰'));
        yield* pressButton('اعمال');

        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Area از ۱٬۳۰۰ تا ۱٬۵۰۰' })).toBeVisible());
        yield* pressButton('توقف «Opened از ۱۵ اسفند ۱۴۰۴ تا ۱ فروردین ۱۴۰۵»');
        yield* requests('[{"phase":["design","built"]},{"area":{"gte":1300,"lte":1500}},{"opened":{"gte":"2026-03-06T00:00:00.000Z","lte":"2026-03-21T20:29:59.999Z"}},{"area":{"not":[null]}}]');
    }),
);
