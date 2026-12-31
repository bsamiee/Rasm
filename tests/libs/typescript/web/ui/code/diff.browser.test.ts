import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { expect } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { DiffCases } from '#/code/diff.cases';

// --- [VALUES] --------------------------------------------------------------------------

const lines = Array.from({ length: 24 }, (_, index) => `const value${index + 1} = ${index + 1};`);

// --- [FIXTURES] ------------------------------------------------------------------------

const rows = (container: HTMLElement, changes: readonly (string | undefined)[]) => [...container.querySelectorAll<HTMLElement>('.part-CodeDiff-row')].filter(({ dataset: { change } }) => changes.includes(change)).map((row) => row.querySelector('code')?.textContent);

const waitUntil = (read: () => unknown, expected: unknown) => Effect.promise(() => expect.poll(read, { timeout: 15_000 }).toEqual(expected));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { layout: 'unified', state: DiffCases.joined },
    { layout: 'split', state: DiffCases.beside },
] as const)(
    'shows a change $layout with the words that differ, and both whole texts once its gaps are open',
    Effect.fnUntraced(function* ({ state }) {
        const { container } = yield* openCase(state);
        yield* waitUntil(() => container.querySelector("[data-syntax='keyword']")?.textContent.trim(), 'const');

        assert.deepStrictEqual(new Set(rows(container, [undefined])), new Set(['const value11 = 11;', 'const value13 = 13;']));
        assert.deepStrictEqual([rows(container, ['delete']), rows(container, ['insert'])], [['const value12 = 12;'], ['const value12 = 120;', 'const extra = true;']]);
        assert.deepStrictEqual(
            [...container.querySelectorAll("ins [data-mark~='inserted'], del [data-mark~='deleted']")].map(({ textContent }) => textContent),
            ['12', '120'],
        );
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: '10 unchanged lines' })));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: '11 unchanged lines' })));
        yield* waitUntil(() => container.querySelectorAll('.part-CodeDiff-expand').length, 0);
        yield* waitUntil(() => container.querySelector('.part-CodeDiff')?.contains(document.activeElement), true);
        const getTexts = (side: 'before' | 'after') =>
            state === DiffCases.joined
                ? rows(container, [undefined, side === 'before' ? 'delete' : 'insert'])
                : [...container.querySelectorAll<HTMLElement>('.part-CodeDiff-row')].filter((row, index) => index % 2 === (side === 'before' ? 0 : 1) && row.dataset['change'] !== 'none').map((row) => row.querySelector('code')?.textContent);

        assert.deepStrictEqual([getTexts('before').join('\n'), getTexts('after').join('\n')], [lines.join('\n'), lines.toSpliced(11, 1, 'const value12 = 120;', 'const extra = true;').join('\n')]);
    }),
);

it.live(
    'gives a line to a person by one tab stop, the arrows and Enter',
    Effect.fnUntraced(function* () {
        const { container, keyboard, expectFocus } = yield* openCase(DiffCases.joined);
        yield* waitUntil(() => container.querySelectorAll(".part-CodeDiff-lineButton[tabindex='0']").length, 1);
        page.getByRole('button', { name: 'Line 11' }).element().focus();
        yield* keyboard('{ArrowDown}');
        yield* expectFocus(page.getByRole('button', { name: 'Deleted line 12' }));
        yield* keyboard('{ArrowDown}');
        yield* expectFocus(page.getByRole('button', { name: 'Added line 12' }));
        yield* keyboard('{Enter}');
        yield* waitUntil(() => container.querySelector('[role=note]')?.textContent, 'Note on after 12');
        yield* keyboard('{Shift>}{Tab}{/Shift}{Tab}');
        yield* expectFocus(page.getByRole('button', { name: 'Added line 12' }));
    }),
);

it.live.each([
    { layout: 'unified', state: DiffCases.decided },
    { layout: 'split', state: DiffCases.decidedBeside },
] as const)(
    'keeps or undoes one part of a change by button and by key and leaves the others, $layout',
    Effect.fnUntraced(function* ({ state }) {
        const { container, keyboard, expectFocus } = yield* openCase(state);
        const read = (name: string) => page.getByRole('status', { name }).element().textContent;
        const change = (name: string) => page.getByRole('group', { name });
        const readChanges = () => [rows(container, ['delete']), rows(container, ['insert'])];
        yield* waitUntil(readChanges, [
            ['const value3 = 3;', 'const value20 = 20;', 'const value24 = 24;'],
            ['const value3 = 33;', 'const extra = true;', 'const last = 0;'],
        ]);
        yield* Effect.promise(() => userEvent.click(change('Change 2 of 4').getByRole('button', { name: 'Undo' })));
        yield* waitUntil(() => read('Decision'), 'undone, 3 left');
        yield* waitUntil(readChanges, [
            ['const value3 = 3;', 'const value20 = 20;', 'const value24 = 24;'],
            ['const value3 = 33;', 'const last = 0;'],
        ]);
        yield* expectFocus(change('Change 2 of 3'));
        yield* keyboard('{Control>}{Enter}{/Control}');
        yield* waitUntil(() => read('Decision'), 'kept, 2 left');
        yield* waitUntil(readChanges, [
            ['const value3 = 3;', 'const value24 = 24;'],
            ['const value3 = 33;', 'const last = 0;'],
        ]);
        yield* expectFocus(change('Change 2 of 2'));
        yield* keyboard('{Control>}{Enter}{/Control}');
        yield* expectFocus(change('Change 1 of 1'));
        yield* keyboard('{Control>}{Backspace}{/Control}');
        yield* waitUntil(() => read('Decision'), 'undone, 0 left');
        yield* expectFocus(page.getByRole('group', { name: 'total.ts' }));
        const decided = `${lines.toSpliced(23, 1, 'const last = 0;').toSpliced(19, 1).join('\n')}\n`;
        assert.deepStrictEqual([read('Before'), read('After')], [decided, decided]);
    }),
);
