import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { actWhenDrawn } from '@rasm/testing/web/act-when-drawn';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { vi } from 'vitest';
import { type Locator, page } from 'vitest/browser';
import { CollectionCases } from '#/collection.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const row = (name: string) => page.getByRole('row', { name });

const expectLog = (text: string) => Effect.promise(() => expect.element(page.getByLabelText('Logged')).toHaveTextContent(text));

const expectRowFocus = (name: string) => Effect.promise(() => expect.element(row(name)).toHaveFocus());

const itemTexts = (container: Element) => [...container.querySelectorAll('.part-Collection-item')].map(({ textContent }) => textContent);

const expectItems = (container: Element, expected: readonly string[]) => Effect.promise(() => expect.poll(() => itemTexts(container)).toStrictEqual(expected));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([['selectable'], ['clickable'], ['linked'], ['plain'], ['grouped'], ['board'], ['table'], ['groupedTable'], ['tree'], ['treeTable'], ['persian'], ['movable'], ['movableBoard'], ['movableTree'], ['movableTable'], ['pair'], ['emptyBasket'], ['growing'], ['empty']] as const)(
    'reads well to a screen reader: %s',
    Effect.fnUntraced(function* ([state]) {
        const { container } = yield* openCase(CollectionCases[state]);
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.effect(
    'walks, chooses and extends by keys, and passes over a row that is locked',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(CollectionCases.selectable);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('{ArrowDown}');
        yield* expectRowFocus('Ann');
        yield* keyboard(' ');
        yield* expectLog('a');
        yield* keyboard('{Shift>}{ArrowDown}{ArrowDown}{/Shift}');
        yield* expectLog('a c');
        yield* Effect.promise(() => expect.element(row('Bo')).toHaveAttribute('aria-disabled', 'true'));
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Select all' }).click());
        yield* expectLog('a c d');
        yield* Effect.promise(() => page.getByRole('button', { name: 'Clear selection' }).click());
        yield* expectLog('');
        yield* expectRowFocus('Cy 10');
    }),
);

it.effect(
    'keeps what is chosen while a search hides it, says so, and lets go of rows that are gone',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.selectable);
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Select Ann' }).click());
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('cy');
        yield* expectItems(container, ['Cy 10', 'Cy 9']);
        yield* Effect.promise(() => expect.element(page.getByText('1 selected, 1 hidden')).toBeVisible());
        yield* keyboard('{Escape}');
        yield* expectItems(container, ['Ann', 'Bo', 'Cy 10', 'Cy 9']);
        yield* Effect.promise(() => page.getByRole('button', { name: 'Remove' }).click());
        yield* expectItems(container, ['Bo', 'Cy 10', 'Cy 9']);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Remove' })).not.toBeInTheDocument());
    }),
);

it.effect(
    'gives the focus to the first row once the filters are cleared, and leaves it in the search field as rows come back',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.selectable);
        const search = page.getByRole('searchbox');
        yield* Effect.promise(() => search.click());
        yield* keyboard('zzz{Tab}');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Clear search and filters' })).toHaveFocus());
        yield* keyboard('{Enter}');
        yield* expectRowFocus('Ann');
        yield* Effect.promise(() => search.click());
        yield* keyboard('cyz{Backspace}');
        yield* expectItems(container, ['Cy 10', 'Cy 9']);
        yield* Effect.promise(() => expect.element(search).toHaveFocus());
    }),
);

it.effect(
    'gives the focus to the search field where no row can take it once the filters are cleared',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.plain);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('zzz{Tab}{Enter}');
        yield* expectItems(container, ['Ann', 'Bo', 'Cy 10', 'Cy 9']);
        yield* Effect.promise(() => expect.element(page.getByRole('searchbox')).toHaveFocus());
    }),
);

it.effect(
    'opens by a press, by Enter and from the search field, and chooses by a press with a modifier',
    Effect.fnUntraced(function* () {
        const { keyboard, mod } = yield* openCase(CollectionCases.clickable);
        yield* Effect.promise(() => row('Ann').click());
        yield* expectLog('opened a');
        yield* keyboard('{End}');
        yield* expectRowFocus('Cy 9');
        yield* keyboard('{Enter}');
        yield* expectLog('opened d');
        yield* Effect.promise(() => row('Bo').click({ force: true }));
        yield* expectLog('opened d');
        yield* Effect.promise(() => row('Cy 10').click({ modifiers: [mod] }));
        yield* expectLog('c');
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('cy 9{Enter}');
        yield* expectLog('opened d');
    }),
);

it.effect(
    'is a link where a row has an address, and focus rests on the link',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(CollectionCases.linked);
        const link = page.getByRole('link', { name: 'Ann' });
        yield* Effect.promise(() => expect.element(link).toHaveAttribute('href', '#a'));
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('{ArrowDown}');
        yield* Effect.promise(() => expect.element(link).toHaveFocus());
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.poll(() => location.hash).toBe('#a'));
    }),
);

it.effect(
    'draws every column of a board, one without cards too, and says which is full',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.board);
        const columns = [...container.querySelectorAll<HTMLElement>('.part-Collection-heading')].map((heading) => [heading.textContent, Object.hasOwn(heading.dataset, 'full')]);
        assert.deepStrictEqual(columns, [
            ['Paid3 of 3', true],
            ['Pending1 of 3', false],
            ['Refunded0 of 3', false],
        ]);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('{ArrowDown}');
        yield* expectRowFocus('Ann');
        yield* keyboard('{ArrowDown}');
        yield* expectRowFocus('Cy 10');
        yield* keyboard('{ArrowUp}{ArrowRight}');
        yield* expectRowFocus('Bo');
    }),
);

it.effect.each([
    ['tree', 'ArrowRight', 'ArrowLeft'],
    ['treeTable', 'ArrowRight', 'ArrowLeft'],
    ['persian', 'ArrowLeft', 'ArrowRight'],
] as const)(
    'goes into and out of a branch by the arrows of the reader: %s',
    Effect.fnUntraced(function* ([state, inward, outward]) {
        const { container, keyboard } = yield* openCase(CollectionCases[state]);
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('{ArrowDown}');
        yield* expectRowFocus('Plans');
        yield* keyboard(`{${inward}}`);
        yield* expectRowFocus('Ground floor');
        yield* keyboard(`{ArrowDown}{${outward}}`);
        yield* expectItems(container, ['Plans', 'Ground floor', 'Upper floors', 'Notes']);
        yield* keyboard(`{${outward}}`);
        yield* expectRowFocus('Plans');
        yield* keyboard(`{${outward}}`);
        yield* expectItems(container, ['Plans', 'Notes']);
        yield* keyboard('{Enter}');
        yield* expectLog('opened plans');
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('first');
        yield* expectItems(container, ['Plans', 'Upper floors', 'First floor']);
        yield* Effect.promise(() => expect.element(row('Plans').getByRole('button', { expanded: true })).toBeInTheDocument());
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
        const { container, keyboard } = yield* openCase(CollectionCases.table);
        const headings = () => [...container.querySelectorAll('.part-CollectionTable-sort')].map(({ textContent }) => textContent);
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
        yield* keyboard('{ArrowRight}');
        yield* Effect.promise(() => expect.element(edge).toHaveAttribute('aria-valuenow', `${Math.round(width + 16)}`));
        yield* press('Columns');
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Status' }).click());
        yield* Effect.promise(() => expect.poll(headings).toStrictEqual(['Id', 'Total', 'Customer', 'Status']));
    }),
);

it.live(
    'listens for every pointer event of the page before the rows of a table are styled',
    Effect.fnUntraced(function* () {
        const listeners = vi.spyOn(EventTarget.prototype, 'addEventListener');
        const reads = vi.spyOn(Element.prototype, 'checkVisibility');
        yield* openCase(CollectionCases.table);
        const calls = () => listeners.mock.calls.map(([type], index) => ({ type, target: listeners.mock.contexts[index], order: listeners.mock.invocationCallOrder[index] ?? 0 }));
        const handle = page.getByRole('separator', { name: 'Width of Customer' }).element();
        yield* Effect.promise(() => expect.poll(() => calls().some(({ target }) => target === handle)).toBe(true));
        const [styled = 0] = reads.mock.invocationCallOrder;
        const pageEvents = calls().filter(({ type, target }) => type.startsWith('pointer') && (target === document || target === globalThis));
        const early = new Set(pageEvents.filter(({ order }) => order < styled).map(({ type }) => type));
        assert.isAbove(styled, 0);
        assert.deepStrictEqual(
            pageEvents.map(({ type }) => type).filter((type) => !early.has(type)),
            [],
        );
    }),
);

it.effect.each([['selectable'], ['movable']] as const)(
    'says Select all in sight, over the boxes of the rows it chooses: %s',
    Effect.fnUntraced(function* ([state]) {
        yield* openCase(CollectionCases[state]);
        const all = page.getByRole('checkbox', { name: 'Select all' });
        yield* Effect.promise(() => expect.element(all).toHaveTextContent('Select all'));
        assert.closeTo(all.element().getBoundingClientRect().left, page.getByRole('checkbox', { name: 'Select Ann' }).element().getBoundingClientRect().left, 0.5);
    }),
);

it.live(
    'moves a row by keys from its handle, and says where it is on the way',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.movable);
        const handle = page.getByRole('button', { name: 'Move Ann' });
        const hears = (text: string) => Effect.promise(() => expect.poll(() => [...container.querySelectorAll(`[role='status']`)].map(({ textContent }) => textContent).join(' ')).toContain(text));
        yield* Effect.sync(() => {
            const element = handle.element();
            assert.instanceOf(element, HTMLElement);
            element.focus();
        });
        yield* keyboard('{Enter}');
        yield* hears('Ann picked up, position 1 of 4.');
        yield* keyboard('{ArrowDown}{ArrowDown}');
        yield* hears('Ann moved to position 3 of 4.');
        yield* keyboard('{Enter}');
        yield* expectItems(container, ['Bo', 'Cy 10', 'Ann', 'Cy 9']);
        yield* expectLog('a to , before d');
        yield* Effect.promise(() => expect.element(handle).toHaveFocus());
        yield* keyboard('{Enter}{ArrowUp}{Escape}');
        yield* hears('Ann move canceled.');
        yield* expectItems(container, ['Bo', 'Cy 10', 'Ann', 'Cy 9']);
    }),
);

it.effect(
    'moves the chosen rows as one block without a drag, and not while a search hides rows',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.movable);
        const press = (role: 'button' | 'checkbox', name: string) => Effect.promise(() => page.getByRole(role, { name }).click());
        yield* press('checkbox', 'Select Ann');
        yield* press('checkbox', 'Select Cy 10');
        yield* press('button', 'Move later');
        yield* expectItems(container, ['Bo', 'Ann', 'Cy 10', 'Cy 9']);
        yield* Effect.promise(() => page.getByRole('combobox', { name: 'Move to position' }).selectOptions('3 of 3'));
        yield* expectItems(container, ['Bo', 'Cy 9', 'Ann', 'Cy 10']);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Move later' })).toHaveAttribute('aria-disabled', 'true'));
        yield* press('button', 'Move earlier');
        yield* press('button', 'Move earlier');
        yield* keyboard('{Enter}');
        yield* expectItems(container, ['Ann', 'Cy 10', 'Bo', 'Cy 9']);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Move earlier' })).toHaveFocus());
        yield* Effect.promise(() => page.getByRole('searchbox').click());
        yield* keyboard('cy');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Move earlier' })).not.toBeInTheDocument());
    }),
);

it.effect(
    'moves a card to another column by keys, past one that refuses it',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.movableBoard);
        const focus = (name: string) =>
            Effect.sync(() => {
                const element = page.getByRole('button', { name: `Move ${name}` }).element();
                assert.instanceOf(element, HTMLElement);
                element.focus();
            });
        const counts = () => [...container.querySelectorAll('.part-Collection-count')].map(({ textContent }) => textContent);
        yield* focus('Ann');
        yield* keyboard('{Enter}{ArrowRight}{Enter}');
        yield* Effect.promise(() => expect.poll(counts).toStrictEqual(['2 of 3', '2 of 3', '0 of 3']));
        yield* focus('Cy 9');
        yield* keyboard('{Enter}{ArrowRight}{ArrowRight}{Enter}');
        yield* Effect.promise(() => expect.poll(counts).toStrictEqual(['1 of 3', '2 of 3', '1 of 3']));
    }),
);

it.effect(
    'moves a branch among its neighbors with what it holds',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(CollectionCases.movableTree);
        yield* Effect.promise(() => page.getByRole('checkbox', { name: 'Select Upper floors' }).click());
        yield* Effect.promise(() => page.getByRole('button', { name: 'Move earlier' }).click());
        yield* expectItems(container, ['Plans', 'Upper floors', 'First floor', 'Ground floor', 'Notes']);
    }),
);

it.live(
    'drags a row to its new place by pointer',
    Effect.fnUntraced(function* () {
        const { container, pointer } = yield* openCase(CollectionCases.movable);
        const middle = (name: string, down = 0) => {
            const { left, top, width, height } = row(name).element().getBoundingClientRect();
            return { coords: { x: left + width / 2, y: top + height / 2 + down } };
        };
        yield* Effect.addFinalizer(() => pointer({ keys: '[/MouseLeft]' }));
        yield* pointer({ ...middle('Ann'), keys: '[MouseLeft>]' });
        yield* pointer(middle('Ann', 12));
        yield* pointer(middle('Cy 10', 2));
        yield* pointer(middle('Cy 10', 4));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectItems(container, ['Bo', 'Cy 10', 'Ann', 'Cy 9']);
    }),
);

it.effect(
    'shows a row the page makes current, in its closed branch too, and leaves focus in the search field',
    Effect.fnUntraced(function* () {
        const { container, expectFocus } = yield* openCase(CollectionCases.sought);
        const search = page.getByRole('searchbox');
        yield* Effect.promise(() => search.click());
        yield* Effect.promise(() =>
            page
                .getByRole('button', { name: 'Show first floor' })
                .element()
                .dispatchEvent(new MouseEvent('click', { bubbles: true }))
                ? Promise.resolve()
                : Promise.reject(new Error('click was refused')),
        );
        yield* expectItems(container, ['Plans', 'Ground floor', 'Upper floors', 'First floor', 'Notes']);
        yield* Effect.promise(() => expect.element(page.getByRole('row', { name: 'First floor' })).toHaveAttribute('aria-current', 'true'));
        yield* expectFocus(search);
    }),
);

it.live(
    'tells why a column refuses a card held over it, and leaves the card where it was',
    Effect.fnUntraced(function* () {
        const { container, pointer } = yield* openCase(CollectionCases.movableBoard);
        const middle = (locator: Locator, down = 0) => {
            const { left, top, width, height } = locator.element().getBoundingClientRect();
            return { coords: { x: left + width / 2, y: top + height / 2 + down } };
        };
        const refunded = page.getByRole('rowgroup', { name: 'Refunded' });
        yield* Effect.addFinalizer(() => pointer({ keys: '[/MouseLeft]' }));
        yield* pointer({ ...middle(row('Ann')), keys: '[MouseLeft>]' });
        yield* pointer(middle(row('Ann'), 12));
        yield* pointer(middle(refunded, 2));
        yield* pointer(middle(refunded, 4));
        yield* Effect.promise(() => expect.poll(() => [...container.querySelectorAll(`[role='status']`)].map(({ textContent }) => textContent).join(' ')).toContain('Ann keeps her order'));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectItems(container, ['Ann', 'Cy 10', 'Cy 9', 'Bo']);
    }),
);

const readPair = () => ['Library', 'Basket'].map((name) => itemTexts(page.getByRole('grid', { name }).element()));

it.live.each([
    ['takes a row of another collection', 'pair', 'Ann', { name: 'Cy 9', down: 24 }, 'took a', [['Bo'], ['Cy 9', 'Ann', 'Cy 10']]],
    ['takes its first row', 'emptyBasket', 'Ann', { name: 'Nothing here yet', down: 0 }, 'took a', [['Bo'], ['Ann']]],
    [
        'still moves a row of its own',
        'pair',
        'Cy 9',
        { name: 'Cy 10', down: 24 },
        'took d',
        [
            ['Ann', 'Bo'],
            ['Cy 10', 'Cy 9'],
        ],
    ],
] as const)(
    'beside another collection, %s by pointer',
    Effect.fnUntraced(function* ([, state, from, to, log, expected]) {
        const { pointer } = yield* openCase(CollectionCases[state]);
        const onName = (name: string, down = 0) => {
            const { left, top, height } = page.getByText(name, { exact: true }).element().getBoundingClientRect();
            return { coords: { x: left + 8, y: top + height / 2 + down } };
        };
        yield* Effect.addFinalizer(() => pointer({ keys: '[/MouseLeft]' }));
        yield* pointer({ ...onName(from), keys: '[MouseLeft>]' });
        yield* pointer(onName(from, 12));
        yield* pointer(onName(to.name, to.down));
        yield* pointer(onName(to.name, to.down + 2));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectLog(log);
        yield* Effect.promise(() => expect.poll(readPair).toStrictEqual(expected));
    }),
);

it.live(
    'takes a row of another collection by keys, and says that it did',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openCase(CollectionCases.pair);
        yield* Effect.sync(() => {
            const element = page.getByRole('button', { name: 'Move Ann' }).element();
            assert.instanceOf(element, HTMLElement);
            element.focus();
        });
        yield* keyboard('{Enter}');
        yield* keyboard('{ArrowRight}');
        yield* Effect.promise(() => expect.poll(() => [...container.querySelectorAll(`[role='status']`)].map(({ textContent }) => textContent).join(' ')).toContain('1 row moved to position'));
        yield* keyboard('{Enter}');
        yield* expectLog('took a');
        yield* Effect.promise(() => expect.poll(() => readPair()[0]).toStrictEqual(['Bo']));
    }),
);

it.live(
    'stays at its end while it grows, stands still once a person scrolled up, and goes back by its button',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(CollectionCases.growing);
        const scroller = container.querySelector('.part-Collection-scroller');
        assert.isNotNull(scroller);
        const isAtEnd = Effect.promise(() => expect.poll(() => Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop)).toBeLessThanOrEqual(1));
        const grow = Effect.promise(() => page.getByRole('button', { name: 'Add rows' }).click());
        const count = (expected: number) => Effect.promise(() => expect.poll(() => itemTexts(container).length).toBe(expected));
        const toEnd = page.getByRole('button', { name: 'Go to the end' });
        yield* isAtEnd;
        yield* grow;
        yield* count(8);
        yield* isAtEnd;
        yield* Effect.sync(() => scroller.scrollTo({ top: 20, behavior: 'instant' }));
        yield* Effect.promise(() => expect.element(toEnd).toBeVisible());
        const { scrollTop } = scroller;
        yield* grow;
        yield* count(13);
        yield* Effect.promise(() => expect.poll(() => Math.abs(scroller.scrollTop - scrollTop)).toBeLessThanOrEqual(1));
        yield* Effect.promise(() => toEnd.click());
        yield* isAtEnd;
        yield* grow;
        yield* count(18);
        yield* isAtEnd;
    }),
);

it.live.each([['longList'], ['longTree'], ['longTable']] as const)(
    'lays out the rows near the window alone, keeps the height of the page as it scrolls, and measures no far row for a key: %s',
    Effect.fnUntraced(function* ([state]) {
        const { container, keyboard } = yield* openCase(CollectionCases[state]);
        const rows = [...container.querySelectorAll<HTMLElement>('.part-Collection-row')];
        const countSkipped = () => rows.filter((element) => !element.checkVisibility({ contentVisibilityAuto: true })).length;
        const readFocusIndex = () => rows.findIndex((element) => element.matches(':focus'));
        yield* Effect.promise(() => expect.poll(countSkipped).toBeGreaterThan(rows.length / 2));
        const { height = 0 } = rows[0]?.getBoundingClientRect() ?? {};
        const readPageHeight = () => document.documentElement.scrollHeight;
        const initialHeight = readPageHeight();
        const heights = yield* Effect.forEach(Array.range(1, 10), (step) => Effect.sync(() => window.scrollTo({ top: (readPageHeight() * step) / 10, behavior: 'instant' })).pipe(Effect.andThen(nextFrame), Effect.andThen(nextFrame), Effect.map(readPageHeight)));
        assert.deepStrictEqual(
            heights.filter((pageHeight) => Math.abs(pageHeight - initialHeight) > height),
            [],
        );
        yield* Effect.sync(() => rows[0]?.focus());
        const measure = vi.spyOn(Element.prototype, 'getBoundingClientRect');
        yield* keyboard('{ArrowDown}');
        const measured = new Set<unknown>(measure.mock.contexts);
        assert.isBelow(rows.filter((element) => measured.has(element)).length, rows.length / 2);
        assert.strictEqual(readFocusIndex(), 1);
        yield* keyboard('{Control>}{End}{/Control}');
        yield* Effect.promise(() => expect.poll(readFocusIndex).toBe(rows.length - 1));
        const { top = 0, bottom = 0 } = rows[0]?.closest('[data-roving]')?.getBoundingClientRect() ?? {};
        const pageRows = (Math.min(bottom, window.innerHeight) - Math.max(top, 0)) / height;
        yield* keyboard('{PageUp}');
        yield* Effect.promise(() => expect.poll(() => Math.abs(rows.length - 1 - pageRows - readFocusIndex())).toBeLessThanOrEqual(1));
    }),
);

it.live(
    'names a group of a table once, takes a row past the edge of a chunk to its end and into the next group by keys, and to its start over the heading by pointer',
    Effect.fnUntraced(function* () {
        const { container, keyboard, pointer } = yield* openCase(CollectionCases.movableTable);
        assert.isAbove(container.querySelectorAll('.part-Collection-chunk').length, 1);
        assert.lengthOf(page.getByRole('rowgroup', { name: 'Paid' }).elements(), 1);
        assert.lengthOf(page.getByRole('row').elements(), 9);
        const handle = page.getByRole('button', { name: 'Move Customer 14' });
        yield* Effect.sync(() => {
            const element = handle.element();
            assert.instanceOf(element, HTMLElement);
            element.focus();
        });
        yield* keyboard('{Enter}{End}{Enter}');
        yield* expectLog('order-14 to paid, before nothing');
        yield* expectItems(container, ['order-15', 'order-16', 'order-17', 'order-18', 'order-14', 'order-19']);
        yield* Effect.promise(() => expect.element(handle).toHaveFocus());
        const middle = (locator: Locator, down = 0) => {
            const { left, top, width, height } = locator.element().getBoundingClientRect();
            return { coords: { x: left + width / 2, y: top + height / 2 + down } };
        };
        const heading = page.getByRole('button', { name: 'Close Paid' });
        yield* Effect.addFinalizer(() => pointer({ keys: '[/MouseLeft]' }));
        yield* pointer({ ...middle(row('Customer 14')), keys: '[MouseLeft>]' });
        yield* pointer(middle(row('Customer 14'), -12));
        yield* pointer(middle(heading, 2));
        yield* pointer(middle(heading, 4));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectLog('order-14 to paid, before order-15');
        yield* expectItems(container, ['order-14', 'order-15', 'order-16', 'order-17', 'order-18', 'order-19']);
        yield* Effect.sync(() => {
            const element = handle.element();
            assert.instanceOf(element, HTMLElement);
            element.focus();
        });
        yield* keyboard('{Enter}{End}{ArrowDown}{Enter}');
        yield* expectLog('order-14 to pending, before order-19');
        yield* expectItems(container, ['order-15', 'order-16', 'order-17', 'order-18', 'order-14', 'order-19']);
        yield* Effect.promise(() => expect.element(handle).toHaveFocus());
    }),
);

it.live(
    'sizes a column by an arrow pressed as the table appears, and keeps the arrow from scrolling the table',
    Effect.fnUntraced(function* () {
        const { answer } = yield* actWhenDrawn('[role="separator"][aria-label="Width of Customer"]', (element) => {
            const event = new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true, cancelable: true, composed: true });
            const { width = 0 } = element.closest('th')?.getBoundingClientRect() ?? {};
            element.dispatchEvent(event);
            return { width, isTaken: event.defaultPrevented };
        });
        yield* openCase(CollectionCases.table);
        const { width, isTaken } = yield* answer;
        yield* Effect.promise(() => expect.element(page.getByRole('separator', { name: 'Width of Customer' })).toHaveAttribute('aria-valuenow', `${Math.round(width + 16)}`));
        assert.isTrue(isTaken);
    }),
);
