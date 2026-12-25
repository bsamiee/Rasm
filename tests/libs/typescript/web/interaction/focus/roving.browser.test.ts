import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { RegisterCases, RovingCases } from '#/focus/roving.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const cell = (name: string) => page.getByRole('gridcell', { name, exact: true });

const button = (name: string) => page.getByRole('button', { name, exact: true });

const stops = () => [...page.getByRole('grid').element().querySelectorAll('[tabindex="0"]')].map((element) => element.ariaLabel);

const press = (name: string) => Effect.promise(() => userEvent.click(button(name)));

const enter = Effect.fnUntraced(function* (state: (typeof RovingCases)[keyof typeof RovingCases]) {
    const opened = yield* openCase(state);
    yield* press('Add cover');
    yield* opened.keys('{Tab}');
    return opened;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { keys: '{ArrowRight}{ArrowDown}', reaches: 'Detail', by: 'a step along and one down' },
    { keys: '{ArrowDown}{ArrowDown}{ArrowRight}{ArrowRight}', reaches: 'Roof', by: 'the short last row' },
    { keys: '{End}', reaches: 'Section', by: 'End of its row' },
    { keys: '{Control>}{End}{/Control}{Home}', reaches: 'Site', by: 'Ctrl with End, then Home of that row' },
    { keys: '{ArrowRight}{ArrowRight}{ArrowRight}', reaches: 'Section', by: 'a step past the end of a row' },
    { keys: '{PageDown}', reaches: 'Site', by: 'a page' },
])('reaches $reaches in rows of three by $by', ({ keys, reaches }) =>
    Effect.gen(function* () {
        const opened = yield* enter(RovingCases.wrappedRows);
        yield* opened.focused(cell('Cover'));
        yield* opened.keys(keys);
        yield* opened.focused(cell(reaches));
        assert.deepStrictEqual(stops(), [reaches]);
    }),
);

it.live.each([
    { state: RovingCases.rounded, by: 'a part of a pixel' },
    { state: RovingCases.stacked, by: '8 px' },
])('steps through rows whose cells overlap by $by', ({ state }) =>
    Effect.gen(function* () {
        const { keys, focused } = yield* enter(state);
        yield* keys('{ArrowDown}');
        yield* focused(cell('Elevation'));
        yield* keys('{ArrowRight}{ArrowUp}');
        yield* focused(cell('Plan'));
        yield* keys('{End}');
        yield* focused(cell('Section'));
    }),
);

it.live(
    'steps to the left through right-to-left rows',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* enter(RovingCases.mirrored);
        yield* keys('{ArrowLeft}');
        yield* focused(cell('Plan'));
        yield* keys('{End}');
        yield* focused(cell('Section'));
    }),
);

it.live(
    'goes round a row and a column where it wraps',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* enter(RovingCases.laps);
        yield* keys('{ArrowLeft}');
        yield* focused(cell('Section'));
        yield* keys('{ArrowUp}');
        yield* focused(cell('Roof'));
    }),
);

it.live(
    'reaches every row in turn from the end of the one before, whatever their lengths, and goes round',
    Effect.fnUntraced(function* () {
        const { keys, heard } = yield* enter(RovingCases.levels);
        const focused = yield* heard('focusin');
        const rows = () => Array.dedupeAdjacent(focused().map(({ target }) => (target instanceof HTMLElement ? target.ariaLabel?.split('.')[0] : undefined)));
        yield* keys('{ArrowDown}{End}'.repeat(11));
        assert.deepStrictEqual(rows(), ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'Cover']);
        yield* keys('{ArrowUp}{End}'.repeat(10));
        assert.deepStrictEqual(rows().slice(11), ['9', '8', '7', '6', '5', '4', '3', '2', '1', '0']);
    }),
);

it.live(
    'pages by what the window shows of a list longer than it',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RovingCases.long);
        yield* keys('{Tab}{Tab}{PageDown}');
        const reached = document.activeElement?.getBoundingClientRect().top ?? 0;
        yield* focused(cell('A37'));
        assert.isBelow(reached, innerHeight);
    }),
);

it.live(
    'goes to a row by a letter of two code units',
    Effect.fnUntraced(function* () {
        const { focused } = yield* enter(RovingCases.script);
        document.activeElement?.dispatchEvent(new KeyboardEvent('keydown', { key: '𞤢', bubbles: true }));
        yield* focused(cell('𞤀𞤣𞤤𞤢𞤥'));
    }),
);

it.live.each([
    { keys: '{ArrowUp}', reaches: 'A10', by: 'round the top' },
    { keys: '{ArrowUp}{ArrowDown}', reaches: 'A1', by: 'round the top and back' },
    { keys: '{PageDown}', reaches: 'A10', by: 'a page past the short last row' },
    { keys: '{ArrowRight}{ArrowRight}{ArrowUp}{ArrowUp}', reaches: 'A7', by: 'the short last row' },
])('reaches $reaches in a drawn grid of three columns by $by', ({ keys: pressed, reaches }) =>
    Effect.gen(function* () {
        const { keys, focused } = yield* openCase(RegisterCases.columns);
        yield* keys(`{Tab}${pressed}`);
        yield* focused(page.getByRole('option', { name: reaches, exact: true }));
    }),
);

it.live(
    'is one stop for Tab, and keeps it on the row in focus as rows come and go',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RovingCases.wrappedRows);
        yield* press('Add cover');
        yield* keys('{Tab}{ArrowDown}');
        yield* focused(cell('Elevation'));
        yield* keys('{Tab}');
        yield* focused(button('Remove current'));
        yield* keys('{Shift>}{Tab}{/Shift}');
        yield* focused(cell('Elevation'));
        yield* press('Remove current');
        yield* Effect.promise(() => expect.element(cell('Elevation')).not.toBeInTheDocument());

        assert.deepStrictEqual(stops(), ['Cover']);
    }),
);

it.live(
    'hands focus to a lone button, and takes Enter into a cell of two and Escape out of it',
    Effect.fnUntraced(function* () {
        const { keys, focused, reads } = yield* enter(RovingCases.controls);
        yield* keys('{ArrowRight}');
        yield* focused(button('Rename Plan'));
        yield* keys('{ArrowRight}');
        yield* focused(cell('Section'));
        yield* keys('{Enter}');
        yield* focused(button('Rename Section'));
        yield* keys('{Tab}');
        yield* focused(button('Delete Section'));
        yield* keys('{Escape}');
        yield* focused(cell('Section'));
        yield* reads('Reports', 'Cover Plan Section');
    }),
);

it.live(
    'leaves the arrows to a text field inside a cell',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* enter(RovingCases.controls);
        const note = page.getByRole('textbox', { name: 'Note on Elevation' });
        yield* keys('{ArrowDown}');
        yield* focused(cell('Elevation'));
        yield* keys('{Enter}ab{ArrowLeft}c');
        yield* focused(note);
        yield* Effect.promise(() => expect.element(note).toHaveValue('acb'));
    }),
);

it.live(
    'opens at its current row and goes to the row whose name is typed',
    Effect.fnUntraced(function* () {
        const { keys, focused, reads } = yield* openCase(RovingCases.typeahead);
        assert.deepStrictEqual(stops(), ['Elevation']);
        yield* press('Add cover');
        yield* keys('{Tab}');
        yield* focused(cell('Elevation'));
        yield* keys('si');
        yield* focused(cell('Site'));
        yield* reads('Reports', 'Elevation Schedule Site');
    }),
);

it.live(
    'tells a press from a key, with Shift and Ctrl held',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(RovingCases.wrappedRows);
        yield* Effect.promise(() => userEvent.click(cell('Section')));
        yield* keys('{Shift>}{ArrowRight}{/Shift}{Control>}{ArrowLeft}{/Control}{Enter} ');
        yield* reads('Reports', 'Section* +Elevation Section* open Section mark Section');
    }),
);

it.live(
    'goes to the row now in the place of the one a key removed',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* enter(RovingCases.wrappedRows);
        yield* keys('{ArrowRight}');
        yield* focused(cell('Plan'));
        yield* keys('{Delete}');
        yield* focused(cell('Section'));
        yield* keys('{Delete}{ArrowRight}');
        yield* Effect.promise(() => expect.element(cell('Section')).not.toBeInTheDocument());
        assert.strictEqual(document.activeElement === document.body, false);
    }),
);

it.live(
    'keeps Enter from a drag handle, which F2 reaches',
    Effect.fnUntraced(function* () {
        const { keys, focused, reads } = yield* enter(RovingCases.controls);
        yield* keys('{Control>}{End}{/Control}{Enter}');
        yield* focused(cell('Detail'));
        yield* keys('{F2}');
        yield* focused(button('Drag Detail'));
        yield* reads('Reports', 'Cover Detail* open Detail');
    }),
);

it.live(
    'walks a list of 500 rows that draws 8, by quick arrows, pages and End',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RegisterCases.long);
        const row = (id: string) => page.getByRole('option', { name: id, exact: true });
        yield* keys('{Tab}{ArrowDown}{ArrowDown}');
        yield* focused(row('A3'));
        yield* keys('{PageDown}{PageDown}{PageDown}');
        yield* focused(row('A15'));
        yield* keys('{End}');
        yield* focused(row('A500'));
        yield* keys('{Home}{ArrowUp}');
        yield* focused(row('A1'));
    }),
);
