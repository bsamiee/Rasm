import { expect, it } from '@effect/vitest';
import { Clipboard } from '@rasm/testing/web/clipboard';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ClipboardCases } from '#/clipboard.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const focusRows = Effect.sync(() => page.getByRole('button', { name: 'Selected sheets' }).element().focus());

const note = page.getByRole('textbox', { name: 'Note' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'gives back each copied item with all its types',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.editable);
        yield* focusRows;
        yield* Clipboard.copy;
        yield* expectStatus('Reports', 'copied');
        yield* Clipboard.paste;
        yield* expectStatus('Reports', 'copied | Plan at https://example.com/plan, Section at https://example.com/section');
    }),
);

it.live(
    'gives a text field one line per item',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.editable);
        yield* focusRows;
        yield* Clipboard.copy;
        yield* Effect.promise(() => userEvent.click(note));
        yield* Clipboard.paste;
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
        yield* Clipboard.copy;
        yield* Effect.promise(() => userEvent.click(note));
        yield* Clipboard.paste;
        yield* Effect.promise(() => expect.element(note).toHaveValue('Printed at one to fifty'));
        yield* expectStatus('Reports', '');
    }),
);

it.live(
    'cuts and pastes only where the rows can change',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ClipboardCases.readOnly);
        yield* focusRows;
        yield* Clipboard.cut;
        yield* Clipboard.copy;
        yield* Clipboard.paste;
        yield* expectStatus('Reports', 'copied');
    }),
);
