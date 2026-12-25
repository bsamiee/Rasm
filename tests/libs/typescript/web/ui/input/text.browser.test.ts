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
        const { keyboard, expectStatus, expectFocus } = yield* openCase(TextCases.email);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('ada@');
        yield* expectStatus('Value', 'ada@');
        yield* expectStatus('Reports', '');
        yield* keyboard('rasm.dev{Enter}');
        yield* expectStatus('Reports', 'ada@rasm.dev');
        yield* expectFocus(field());
        yield* keyboard('{Tab}');
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('{End}x{Tab}');
        yield* expectStatus('Reports', 'ada@rasm.dev | ada@rasm.devx');
        assert.deepStrictEqual([getComputedStyle(control()).direction, getComputedStyle(document.querySelector('label') ?? control()).direction], ['ltr', 'rtl']);
    }),
);

it.live(
    'keeps what is typed to itself until its end where the caller hears the end alone',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(TextCases.uncontrolled);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('Ground');
        assert.strictEqual(control().value, 'Ground');
        yield* expectStatus('Value', '');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', 'Ground');
        yield* keyboard(' floor{Tab}');
        yield* expectStatus('Reports', 'Ground | Ground floor');
        assert.strictEqual(control().value, 'Ground floor');
    }),
);

it.live(
    'empties a search by its button and by Escape, and keeps the focus',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, expectFocus } = yield* openCase(TextCases.search);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('stair');
        yield* press('پاک کردن جست‌وجو');
        yield* expectStatus('Reports', 'cleared');
        yield* expectFocus(field());
        yield* keyboard('roof{Escape}');
        yield* expectStatus('Reports', 'cleared | cleared');
        yield* keyboard('door');
        yield* focusButton('پاک کردن جست‌وجو');
        yield* keyboard('{Enter}');
        yield* expectStatus('Reports', 'cleared | cleared | cleared');
        yield* expectFocus(field());
        assert.strictEqual(control().value, '');
    }),
);

it.live(
    'shows a password while its button is pressed and hides it on leaving, copies it, and hands it on redacted',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(TextCases.password);
        const copied = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue();
        yield* Effect.addFinalizer(() => Effect.sync(() => copied.mockRestore()));
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('s3cret');
        assert.strictEqual(control().type, 'password');
        yield* press('Show');
        assert.deepStrictEqual([control().type, control().value], ['text', 's3cret']);
        yield* press('Copy');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Copied' })).toBeVisible());
        assert.deepStrictEqual(copied.mock.calls, [['s3cret']]);
        yield* press('Next');
        yield* Effect.promise(() => expect.poll(() => control().type).toBe('password'));
        yield* expectStatus('Reports', 's3cret');
    }),
);

it.live(
    'reads a code in the digits of any script and out of a pasted line, and ends it once when it is whole',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(TextCases.code);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('۴۸-۲ 9');
        yield* expectStatus('Value', '4829');
        yield* keyboard('13{Tab}');
        yield* expectStatus('Reports', '482913');
        assert.deepStrictEqual([control().getAttribute('autocomplete'), control().inputMode], ['one-time-code', 'numeric']);
    }),
);

it.live(
    'shows the rest of a sentence behind the caret, by word with Control and an arrow, whole by a press, and keeps the focus',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, expectFocus } = yield* openCase(TextCases.completed);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('Ground');
        const { right, top, height } = control().getBoundingClientRect();
        const box = document.querySelector('[part~="suggestion"]')?.getBoundingClientRect() ?? new DOMRect();
        assert.isBelow(Math.abs(box.left - right) + Math.abs(box.top + box.height / 2 - top - height / 2), 2);
        yield* keyboard('{Control>}{ArrowRight}{/Control}');
        yield* expectStatus('Value', 'Ground floor');
        yield* Effect.promise(() => userEvent.click(page.getByText('plan', { exact: true })));
        yield* expectStatus('Value', 'Ground floor plan');
        yield* expectStatus('Reports', 'word | whole');
        yield* expectFocus(field());
    }),
);

it.live(
    'grows a note with its lines from the rows it was given',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(TextCases.notes);
        yield* Effect.promise(() => userEvent.click(field()));
        const { height } = control().getBoundingClientRect();
        const line = Number.parseFloat(getComputedStyle(control()).lineHeight);
        yield* keyboard('One{Enter}Two');
        assert.closeTo(control().getBoundingClientRect().height, height, 1);
        yield* keyboard('{Enter}Three{Enter}Four');
        yield* expectStatus('Value', 'One\nTwo\nThree\nFour');
        assert.closeTo(control().getBoundingClientRect().height, height + 2 * line, 1);
    }),
);

it.live.each(Struct.keys(TextCases))(
    'passes a scan as %s',
    Effect.fnUntraced(function* (state) {
        const { container, keyboard } = yield* openCase(TextCases[state]);
        yield* Effect.promise(() => userEvent.click(field()));
        yield* keyboard('12');
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);
