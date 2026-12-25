import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ClipboardCases } from '#/clipboard.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const focusRows = Effect.sync(() => page.getByRole('button', { name: 'Selected sheets' }).element().focus());

const note = page.getByRole('textbox', { name: 'Note' });

const copy = Effect.promise(() => userEvent.copy());

const paste = Effect.promise(() => userEvent.paste());

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'gives back each copied item with all its types',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.editable);
        yield* focusRows;
        yield* copy;
        yield* expectStatus('Reports', 'copied');
        yield* paste;
        yield* expectStatus('Reports', 'copied | Plan at https://example.com/plan, Section at https://example.com/section');
    }),
);

it.live(
    'gives a text field one line per item',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.editable);
        yield* focusRows;
        yield* copy;
        yield* Effect.promise(() => userEvent.click(note));
        yield* paste;
        yield* Effect.promise(() => expect.element(note).toHaveValue('Plan\nSection'));
        yield* expectStatus('Reports', 'copied');
    }),
);

it.live(
    'leaves copy to text the person selected',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.editable);
        yield* focusRows;
        getSelection()?.selectAllChildren(page.getByText('Printed at one to fifty').element());
        yield* copy;
        yield* Effect.promise(() => userEvent.click(note));
        yield* paste;
        yield* Effect.promise(() => expect.element(note).toHaveValue('Printed at one to fifty'));
        yield* expectStatus('Reports', '');
    }),
);

it.live(
    'cuts and pastes only where the rows can change',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.readOnly);
        yield* focusRows;
        yield* Effect.promise(() => userEvent.cut());
        yield* copy;
        yield* paste;
        yield* expectStatus('Reports', 'copied');
    }),
);
