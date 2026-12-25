import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Number, type Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import type { Case } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';
import { RovingFocusCases } from '#/focus/roving.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const cell = (name: string) => page.getByRole('gridcell', { name, exact: true });

const button = (name: string) => page.getByRole('button', { name, exact: true });

const stops = () => [...page.getByRole('grid').element().querySelectorAll('[tabindex="0"]')].map((element) => element.ariaLabel);

const press = (name: string) => Effect.promise(() => userEvent.click(button(name)));

const enter = Effect.fnUntraced(function* (state: (typeof RovingFocusCases)[keyof typeof RovingFocusCases]) {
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
        const opened = yield* enter(RovingFocusCases.wrappedRows);
        yield* opened.focused(cell('Cover'));
        yield* opened.keys(keys);
        yield* opened.focused(cell(reaches));
        assert.deepStrictEqual(stops(), [reaches]);
    }),
);

it.live.each([
    { state: RovingFocusCases.rounded, by: 'a part of a pixel' },
    { state: RovingFocusCases.stacked, by: '8 px' },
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
        const { keys, focused } = yield* enter(RovingFocusCases.mirrored);
        yield* keys('{ArrowLeft}');
        yield* focused(cell('Plan'));
        yield* keys('{End}');
        yield* focused(cell('Section'));
    }),
);

it.live(
    'goes round a row and a column where it wraps',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* enter(RovingFocusCases.laps);
        yield* keys('{ArrowLeft}');
        yield* focused(cell('Section'));
        yield* keys('{ArrowUp}');
        yield* focused(cell('Roof'));
    }),
);

it.live(
    'reaches every row in turn from the end of the one before, whatever their lengths, and goes round',
    Effect.fnUntraced(function* () {
        const { keys, heard } = yield* enter(RovingFocusCases.levels);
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
        const { keys, focused } = yield* openCase(RovingFocusCases.long);
        yield* keys('{Tab}{Tab}{PageDown}');
        const reached = document.activeElement?.getBoundingClientRect().top ?? 0;
        yield* focused(cell('A37'));
        assert.isBelow(reached, innerHeight);
    }),
);

it.live(
    'goes to a row by a letter of two code units',
    Effect.fnUntraced(function* () {
        const { focused } = yield* enter(RovingFocusCases.script);
        document.activeElement?.dispatchEvent(new KeyboardEvent('keydown', { key: '𞤢', bubbles: true }));
        yield* focused(cell('𞤀𞤣𞤤𞤢𞤥'));
    }),
);

it.live.each([
    { keys: '{ArrowUp}', reaches: 'A10', by: 'round the top' },
    { keys: '{ArrowUp}{ArrowDown}', reaches: 'A1', by: 'round the top and back' },
    { keys: '{PageDown}', reaches: 'A10', by: 'a page past the short last row' },
    { keys: '{ArrowRight}{ArrowRight}{ArrowUp}{ArrowUp}', reaches: 'A9', by: 'the short last row, in the column it began in' },
])('reaches $reaches in a drawn grid of three columns by $by', ({ keys: pressed, reaches }) =>
    Effect.gen(function* () {
        const { keys, focused } = yield* openCase(RovingFocusCases.columns);
        yield* keys(`{Tab}${pressed}`);
        yield* focused(page.getByRole('option', { name: reaches, exact: true }));
    }),
);

it.live(
    'is one stop for Tab, and keeps it on the row in focus as rows come and go',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RovingFocusCases.wrappedRows);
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
        const { keys, focused, reads } = yield* enter(RovingFocusCases.controls);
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
        const { keys, focused } = yield* enter(RovingFocusCases.controls);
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
        const { keys, focused, reads } = yield* openCase(RovingFocusCases.typeahead);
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
        const { keys, reads } = yield* openCase(RovingFocusCases.wrappedRows);
        yield* Effect.promise(() => userEvent.click(cell('Section')));
        yield* keys('{Shift>}{ArrowRight}{/Shift}{Control>}{ArrowLeft}{/Control}{Enter} ');
        yield* reads('Reports', 'Section* +Elevation Section* open Section mark Section');
    }),
);

it.live(
    'goes to the row now in the place of the one a key removed',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* enter(RovingFocusCases.wrappedRows);
        yield* keys('{ArrowRight}');
        yield* focused(cell('Plan'));
        yield* keys('{Delete}');
        yield* focused(cell('Section'));
        yield* keys('{Delete}{ArrowRight}');
        yield* Effect.promise(() => expect.element(cell('Section')).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.poll(() => document.activeElement === document.body).toBe(false));
    }),
);

it.live(
    'keeps Enter from a drag handle, which F2 reaches',
    Effect.fnUntraced(function* () {
        const { keys, focused, reads } = yield* enter(RovingFocusCases.controls);
        yield* keys('{ArrowDown}{ArrowRight}{Enter}');
        yield* focused(cell('Detail'));
        yield* keys('{F2}');
        yield* focused(button('Drag Detail'));
        yield* reads('Reports', 'Cover Elevation Detail open Detail');
    }),
);

it.live(
    'walks a list of 500 rows that draws 8, by quick arrows, pages and End',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RovingFocusCases.register);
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

it.live(
    'goes to the row a key asked for though the next key comes before it is drawn',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RovingFocusCases.register);
        const row = (id: string) => page.getByRole('option', { name: id, exact: true });
        yield* keys('{Tab}{End}');
        yield* focused(row('A500'));
        yield* Effect.sync(() =>
            ['Home', 'ArrowUp'].forEach((key) => {
                document.activeElement?.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }));
            }),
        );
        yield* focused(row('A1'));
    }),
);

it.live.each([
    { rows: 'that are all drawn', open: openCase(RovingFocusCases.ragged), role: 'gridcell' },
    { rows: 'of a virtual list in months', open: openCase(RovingFocusCases.months), role: 'option' },
] as const)('goes down and up through uneven rows $rows one at a time, in the column it began in', ({ open, role }) =>
    Effect.gen(function* () {
        const lengths = [5, 2, 5, 1];
        const { keys, focused } = yield* open;
        const at = (line: number, column: number) => page.getByRole(role, { name: `${line + 1}${Number.min(column + 1, lengths[line] ?? 0)}`, exact: true });
        const walk = (key: string, lines: readonly number[]) => Effect.forEach(lines, (line) => Effect.andThen(keys(key), focused(at(line, 3))), { discard: true });
        yield* Effect.sync(() => at(0, 0).element().focus());
        yield* keys('{ArrowRight}{ArrowRight}{ArrowRight}');
        yield* walk('{ArrowDown}', [1, 2, 3]);
        yield* walk('{ArrowUp}', [2, 1, 0]);
    }),
);

it.live.each([
    { layout: 'a line', state: RovingFocusCases.line, moves: { ArrowLeft: 'Plan', ArrowRight: 'Elevation', Home: 'Plan', End: 'Elevation' } },
    { layout: 'a column', state: RovingFocusCases.column, moves: { ArrowUp: 'Plan', ArrowDown: 'Elevation', Home: 'Plan', End: 'Elevation' } },
])('in $layout that wraps takes only the keys that move', ({ state, moves }) =>
    Effect.gen(function* () {
        const { focused, heard, keys } = yield* openCase(state);
        const pressed = yield* heard('keydown');
        const reached: Record.ReadonlyRecord<string, string> = moves;
        yield* Effect.forEach(
            ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End', 'Alt>}{ArrowLeft}{/Alt', 'Alt>}{ArrowRight}{/Alt'],
            (key) =>
                Effect.gen(function* () {
                    yield* Effect.sync(() => cell('Section').element().focus());
                    yield* keys(`{${key}}`);
                    yield* focused(cell(reached[key] ?? 'Section'));
                }),
            { discard: true },
        );
        assert.deepStrictEqual(
            pressed()
                .filter(({ key }) => key !== 'Alt')
                .map(({ key, altKey, defaultPrevented }) => [key, defaultPrevented === (!altKey && key in moves)]),
            pressed()
                .filter(({ key }) => key !== 'Alt')
                .map(({ key }) => [key, true]),
        );
    }),
);

it.live(
    'wraps from the last row of a list that scrolls to its first',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(RovingFocusCases.scrolling);
        yield* Effect.sync(() => cell('Roof').element().focus());
        yield* keys('{ArrowDown}');
        yield* focused(cell('Plan'));
        yield* keys('{ArrowUp}');
        yield* focused(cell('Roof'));
    }),
);

it.live(
    'gives a press between rows, and focus on the list itself, to the row that holds the tab stop',
    Effect.fnUntraced(function* () {
        const { focused, keys, point, within } = yield* openCase(RovingFocusCases.wrappedRows);
        const grid = page.getByRole('grid');
        yield* Effect.promise(() => userEvent.click(cell('Section')));
        yield* point({ ...within(cell('Section'))(-4, 20), keys: '[MouseLeft]' });
        yield* focused(cell('Section'));
        yield* keys('{ArrowLeft}');
        yield* focused(cell('Plan'));
        yield* press('Add cover');
        yield* Effect.sync(() => grid.element().focus());
        yield* focused(cell('Plan'));
    }),
);

it.live(
    'opens and marks a row once however long its key is held',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(RovingFocusCases.wrappedRows);
        yield* keys('{Tab}{Tab}{ >5/}{Enter>5/}{ArrowRight}');
        yield* reads('Reports', 'Plan mark Plan open Plan Section');
    }),
);

it.live(
    'keeps focus on a row that moves to another group, and on the row of a control that switches itself off',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(RovingFocusCases.controls);
        yield* Effect.sync(() => button('Rename Plan').element().focus());
        yield* keys('{Insert}');
        yield* focused(button('Rename Plan'));
        yield* Effect.sync(() => button('Retry Site').element().focus());
        yield* keys('{Enter}');
        yield* Effect.promise(() => expect.element(button('Retry Site')).toBeDisabled());
        yield* focused(cell('Site'));
        yield* keys('{ArrowUp}');
        yield* focused(cell('Section'));
    }),
);

it.live(
    'finds a row by the text a person reads, past a sign drawn before it',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(RovingFocusCases.checked);
        yield* keys('{Tab}{Tab}det');
        yield* focused(cell('Detail'));
    }),
);

it.live(
    'leaves a text field among tools at the end the arrow points to, and not before',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(RovingFocusCases.wide);
        const scale = page.getByRole('textbox', { name: 'Scale' });
        yield* Effect.sync(() => {
            const field = scale.element();
            field.focus();
            Array.fromNullishOr(field instanceof HTMLInputElement ? field : undefined).forEach((input) => input.setSelectionRange(3, 3));
        });
        yield* keys('{ArrowRight}7');
        yield* Effect.promise(() => expect.element(scale).toHaveValue('1:507'));
        yield* keys('{ArrowRight}');
        yield* focused(button('Fill'));
        yield* keys('{ArrowLeft}');
        yield* focused(scale);
    }),
);

it.live(
    'stays one stop for Tab where a narrow page hides the tool that held it',
    Effect.fnUntraced(function* () {
        const { container, focused, keys } = yield* openCase(RovingFocusCases.wide);
        const sheet = yield* attachElement('style');
        yield* Effect.sync(() => {
            sheet.textContent = '[data-tools] { container-type: inline-size } @container (width < 200px) { [data-wide] { display: none } }';
        });
        yield* Effect.sync(() => Array.fromIterable(container.querySelectorAll<HTMLElement>('[data-tools]')).forEach(({ style }) => style.setProperty('inline-size', '180px')));
        yield* Effect.promise(() => expect.element(button('Line')).toHaveAttribute('tabindex', '0'));
        yield* keys('{Tab}');
        yield* focused(button('Line'));
    }),
);

it.live(
    'moves through rows inside a closed shadow root',
    Effect.fnUntraced(function* () {
        const host = yield* attachElement('div');
        const root = host.attachShadow({ mode: 'closed' });
        const container = document.createElement('main');
        yield* Effect.sync(() => root.append(container));
        yield* BrowserCase.mount<Case.AnyComponent, never>(RovingFocusCases.wrappedRows, container);
        yield* Effect.sync(() => root.querySelector<HTMLElement>('[role=gridcell]')?.focus());
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}{ArrowDown}'));
        assert.strictEqual(root.activeElement?.ariaLabel, 'Schedule');
    }),
);
