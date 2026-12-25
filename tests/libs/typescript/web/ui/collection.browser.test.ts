import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { CollectionCases } from '#/collection.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const row = (name: string) => page.getByRole('row', { name });

const expectLog = (text: string) => Effect.promise(() => expect.element(page.getByLabelText('Logged')).toHaveTextContent(text));

const expectFocus = (name: string) => Effect.promise(() => expect.element(row(name)).toHaveFocus());

const itemTexts = (container: Element) => [...container.querySelectorAll(`[part~='Collection-item']`)].map(({ textContent }) => textContent);

const expectItems = (container: Element, expected: readonly string[]) => Effect.promise(() => expect.poll(() => itemTexts(container)).toStrictEqual(expected));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([['selectable'], ['clickable'], ['linked'], ['plain'], ['grouped'], ['board'], ['table'], ['groupedTable'], ['tree'], ['persian'], ['empty']] as const)(
    'reads well to a screen reader: %s',
    Effect.fnUntraced(function* ([state]) {
        const { container } = yield* openCase(CollectionCases[state]);
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.effect(
    'walks, chooses and extends by keys, and passes over a row that is locked',
    Effect.fnUntraced(function* () {
        const { keys } = yield* openCase(CollectionCases.selectable);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('{ArrowDown}');
        yield* expectFocus('Ann');
        yield* keys(' ');
        yield* expectLog('a');
        yield* keys('{Shift>}{ArrowDown}{ArrowDown}{/Shift}');
        yield* expectLog('a c');
        yield* Effect.promise(() => expect.element(row('Bo')).toHaveAttribute('aria-disabled', 'true'));
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Select all' }).click());
        yield* expectLog('a c d');
        yield* Effect.promise(() => page.getByRole('button', { name: 'Clear selection' }).click());
        yield* expectLog('');
    }),
);

it.effect(
    'keeps what is chosen while a search hides it, says so, and lets go of rows that are gone',
    Effect.fnUntraced(function* () {
        const { container, keys } = yield* openCase(CollectionCases.selectable);
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Select Ann' }).click());
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('cy');
        yield* expectItems(container, ['Cy 10', 'Cy 9']);
        yield* Effect.promise(() => expect.element(page.getByText('1 selected, 1 hidden')).toBeVisible());
        yield* keys('{Escape}');
        yield* expectItems(container, ['Ann', 'Bo', 'Cy 10', 'Cy 9']);
        yield* Effect.promise(() => page.getByRole('button', { name: 'Remove' }).click());
        yield* expectItems(container, ['Bo', 'Cy 10', 'Cy 9']);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Remove' })).not.toBeInTheDocument());
    }),
);

it.effect(
    'opens by a press, by Enter and from the search field, and chooses by a press with a modifier',
    Effect.fnUntraced(function* () {
        const { keys, mod } = yield* openCase(CollectionCases.clickable);
        yield* Effect.promise(() => row('Ann').click());
        yield* expectLog('opened a');
        yield* keys('{End}');
        yield* expectFocus('Cy 9');
        yield* keys('{Enter}');
        yield* expectLog('opened d');
        yield* Effect.promise(() => row('Bo').click({ force: true }));
        yield* expectLog('opened d');
        yield* Effect.promise(() => row('Cy 10').click({ modifiers: [mod] }));
        yield* expectLog('c');
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('cy 9{Enter}');
        yield* expectLog('opened d');
    }),
);

it.effect(
    'is a link where a row has an address, and focus rests on the link',
    Effect.fnUntraced(function* () {
        const { keys } = yield* openCase(CollectionCases.linked);
        const link = page.getByRole('link', { name: 'Ann' });
        yield* Effect.promise(() => expect.element(link).toHaveAttribute('href', '#a'));
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('{ArrowDown}');
        yield* Effect.promise(() => expect.element(link).toHaveFocus());
        yield* keys('{Enter}');
        yield* Effect.promise(() => expect.poll(() => location.hash).toBe('#a'));
    }),
);

it.effect(
    'draws every column of a board, one without cards too, and says which is full',
    Effect.fnUntraced(function* () {
        const { container, keys } = yield* openCase(CollectionCases.board);
        const columns = [...container.querySelectorAll<HTMLElement>(`[part~='Collection-heading']`)].map((heading) => [heading.textContent, Object.hasOwn(heading.dataset, 'full')]);
        assert.deepStrictEqual(columns, [
            ['Paid3 of 3', true],
            ['Pending1 of 3', false],
            ['Refunded0 of 3', false],
        ]);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('{ArrowDown}');
        yield* expectFocus('Ann');
        yield* keys('{ArrowDown}');
        yield* expectFocus('Cy 10');
        yield* keys('{ArrowUp}{ArrowRight}');
        yield* expectFocus('Bo');
    }),
);

it.effect.each([
    ['tree', 'ArrowRight', 'ArrowLeft'],
    ['persian', 'ArrowLeft', 'ArrowRight'],
] as const)(
    'goes into and out of a branch by the arrows of the reader: %s',
    Effect.fnUntraced(function* ([state, inward, outward]) {
        const { container, keys } = yield* openCase(CollectionCases[state]);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('{ArrowDown}');
        yield* expectFocus('Plans');
        yield* keys(`{${inward}}`);
        yield* expectFocus('Ground floor');
        yield* keys(`{ArrowDown}{${outward}}`);
        yield* expectItems(container, ['Plans', 'Ground floor', 'Upper floors', 'Notes']);
        yield* keys(`{${outward}}`);
        yield* expectFocus('Plans');
        yield* keys(`{${outward}}`);
        yield* expectItems(container, ['Plans', 'Notes']);
        yield* keys('{Enter}');
        yield* expectLog('opened plans');
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keys('first');
        yield* expectItems(container, ['Plans', 'Upper floors', 'First floor']);
    }),
);

it.effect(
    'sorts a column by its heading with empty cells last both ways, and totals it',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(CollectionCases.table);
        const heading = page.getByRole('columnheader', { name: 'Total' });
        const sort = page.getByRole('button', { name: 'Total', exact: true });
        yield* Effect.promise(() => sort.click());
        yield* expectItems(container, ['a', 'd', 'b', 'c']);
        yield* Effect.promise(() => expect.element(heading).toHaveAttribute('aria-sort', 'descending'));
        yield* Effect.promise(() => sort.click());
        yield* expectItems(container, ['b', 'd', 'a', 'c']);
        yield* Effect.promise(() => sort.click());
        yield* expectItems(container, ['a', 'b', 'c', 'd']);
        assert.include(container.querySelector('tfoot')?.textContent, '174');
    }),
);

it.effect(
    'moves, hides, widens and brings back a column by keys and menus',
    Effect.fnUntraced(function* () {
        const { container, keys } = yield* openCase(CollectionCases.table);
        const headings = () => [...container.querySelectorAll(`[part~='CollectionTable-sort']`)].map(({ textContent }) => textContent);
        const menu = (name: string) => Effect.promise(() => page.getByRole('button', { name: `Options for ${name}` }).click());
        const press = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());
        yield* menu('Total');
        yield* press('Move earlier');
        yield* Effect.promise(() => expect.poll(headings).toStrictEqual(['Id', 'Total', 'Customer', 'Status']));
        yield* menu('Status');
        yield* press('Hide column');
        yield* Effect.promise(() => expect.poll(headings).toStrictEqual(['Id', 'Total', 'Customer']));
        const edge = page.getByRole('separator', { name: 'Width of Customer' });
        const { width } = page.getByRole('columnheader', { name: 'Customer' }).element().getBoundingClientRect();
        yield* Effect.sync(() => {
            const element = edge.element();
            assert.instanceOf(element, HTMLElement);
            element.focus();
        });
        yield* keys('{ArrowRight}');
        yield* Effect.promise(() => expect.element(edge).toHaveAttribute('aria-valuenow', `${Math.round(width + 16)}`));
        yield* press('Columns');
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Status' }).click());
        yield* Effect.promise(() => expect.poll(headings).toStrictEqual(['Id', 'Total', 'Customer', 'Status']));
    }),
);
