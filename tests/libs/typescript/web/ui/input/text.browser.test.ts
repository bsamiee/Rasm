import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Struct } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { TextCases } from '#/input/text.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const field = () => page.getByLabelText('Title', { exact: true });

const focusButton = (name: string) =>
    Effect.sync(() => {
        HTMLElement.prototype.focus.call(page.getByRole('button', { name }).element());
    });

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const control = () => document.querySelector<HTMLInputElement | HTMLTextAreaElement>('input, textarea') ?? new HTMLInputElement();

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports each step of a typed address and its end once, by Enter or by leaving, and writes it left to right on a Persian page',
    Effect.fnUntraced(function* () {
        const { keys, reads, focused } = yield* openCase(TextCases.email);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('ada@');
        yield* reads('Value', 'ada@');
        yield* reads('Reports', '');
        yield* keys('rasm.dev{Enter}');
        yield* reads('Reports', 'ada@rasm.dev');
        yield* focused(field());
        yield* keys('{Tab}');
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('{End}x{Tab}');
        yield* reads('Reports', 'ada@rasm.dev | ada@rasm.devx');
        assert.deepStrictEqual([getComputedStyle(control()).direction, getComputedStyle(document.querySelector('label') ?? control()).direction], ['ltr', 'rtl']);
    }),
);

it.live(
    'keeps what is typed to itself until its end where the caller hears the end alone',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(TextCases.uncontrolled);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('Ground');
        assert.strictEqual(control().value, 'Ground');
        yield* reads('Value', '');
        yield* keys('{Enter}');
        yield* reads('Value', 'Ground');
        yield* keys(' floor{Tab}');
        yield* reads('Reports', 'Ground | Ground floor');
        assert.strictEqual(control().value, 'Ground floor');
    }),
);

it.live(
    'empties a search by its button and by Escape, and keeps the focus',
    Effect.fnUntraced(function* () {
        const { keys, reads, focused } = yield* openCase(TextCases.search);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('stair');
        yield* press('پاک کردن جست‌وجو');
        yield* reads('Reports', 'cleared');
        yield* focused(field());
        yield* keys('roof{Escape}');
        yield* reads('Reports', 'cleared | cleared');
        yield* keys('door');
        yield* focusButton('پاک کردن جست‌وجو');
        yield* keys('{Enter}');
        yield* reads('Reports', 'cleared | cleared | cleared');
        yield* focused(field());
        assert.strictEqual(control().value, '');
    }),
);

it.live(
    'shows a password while its button is pressed and hides it on leaving, copies it, and hands it on redacted',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(TextCases.password);
        const copied = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue();
        yield* Effect.addFinalizer(() => Effect.sync(() => copied.mockRestore()));
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('s3cret');
        assert.strictEqual(control().type, 'password');
        yield* press('Show');
        assert.deepStrictEqual([control().type, control().value], ['text', 's3cret']);
        yield* press('Copy');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Copied' })).toBeVisible());
        assert.deepStrictEqual(copied.mock.calls, [['s3cret']]);
        yield* press('Next');
        yield* Effect.promise(() => expect.poll(() => control().type).toBe('password'));
        yield* reads('Reports', 's3cret');
    }),
);

it.live(
    'reads a code in the digits of any script and out of a pasted line, and ends it once when it is whole',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(TextCases.code);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('۴۸-۲ 9');
        yield* reads('Value', '4829');
        yield* keys('13{Tab}');
        yield* reads('Reports', '482913');
        assert.deepStrictEqual([control().getAttribute('autocomplete'), control().inputMode], ['one-time-code', 'numeric']);
    }),
);

it.live(
    'shows the rest of a sentence behind the caret, by word with Control and an arrow, whole by a press, and keeps the focus',
    Effect.fnUntraced(function* () {
        const { keys, reads, focused } = yield* openCase(TextCases.completed);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('Ground');
        const { right, top, height } = control().getBoundingClientRect();
        const box = document.querySelector('[part~="suggestion"]')?.getBoundingClientRect() ?? new DOMRect();
        assert.isBelow(Math.abs(box.left - right) + Math.abs(box.top + box.height / 2 - top - height / 2), 2);
        yield* keys('{Control>}{ArrowRight}{/Control}');
        yield* reads('Value', 'Ground floor');
        yield* Effect.promise(() => userEvent.click(page.getByText('plan', { exact: true })));
        yield* reads('Value', 'Ground floor plan');
        yield* reads('Reports', 'word | whole');
        yield* focused(field());
    }),
);

it.live(
    'grows a note with its lines from the rows it was given',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(TextCases.notes);
        yield* Effect.promise(() => userEvent.click(field()));
        const { height } = control().getBoundingClientRect();
        yield* keys('One{Enter}Two');
        assert.closeTo(control().getBoundingClientRect().height, height, 1);
        yield* keys('{Enter}Three{Enter}Four');
        yield* reads('Value', 'One\nTwo\nThree\nFour');
        assert.closeTo(control().getBoundingClientRect().height, height * 2, 4);
    }),
);

it.live.each(Struct.keys(TextCases))(
    'passes a scan as %s',
    Effect.fnUntraced(function* (state) {
        const { container, keys } = yield* openCase(TextCases[state]);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keys('12');
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);
