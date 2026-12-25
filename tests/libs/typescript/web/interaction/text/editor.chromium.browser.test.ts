import { it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { EditorCases } from '#/text/editor.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'leaves Enter to an input method, and takes its text back in one step',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus } = yield* openCase(EditorCases.confirmed);
        const word = DeviceInput.compose('図面');
        yield* keyboard('{Tab}A ');
        yield* word.begin;
        yield* pressShortcut('{Enter}');
        yield* expectStatus('Sent', '');
        yield* word.end;
        yield* expectStatus('Value', 'A 図面');
        yield* pressShortcut('z');
        yield* expectStatus('Value', 'A ');
    }),
);

it.live(
    'writes beside a token through an input method',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openCase(EditorCases.selecting);
        const word = DeviceInput.compose('さん');
        yield* keyboard('{Tab}');
        yield* expectFocus(page.getByRole('textbox', { name: 'Message' }));
        yield* word.begin;
        yield* word.end;
        yield* expectStatus('Value', 'Ask [@Ada](person:ada)さん');
    }),
);

it.live(
    'offers what fits a word still being composed, and empties at once when it is sent',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(EditorCases.empty);
        yield* keyboard('{Tab}');
        yield* DeviceInput.compose('@al').begin;
        yield* expectStatus('Offered', '*Alan');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Send' })));
        yield* expectStatus('Sent', '@al');
        yield* expectStatus('Value', '');
        yield* keyboard('b');
        yield* expectStatus('Value', 'b');
    }),
);
