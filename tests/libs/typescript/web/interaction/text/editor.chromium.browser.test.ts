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
        const { chord, keys, reads } = yield* openCase(EditorCases.confirmed);
        const word = DeviceInput.compose('図面');
        yield* keys('{Tab}A ');
        yield* word.begin;
        yield* chord('{Enter}');
        yield* reads('Sent', '');
        yield* word.end;
        yield* reads('Value', 'A 図面');
        yield* chord('z');
        yield* reads('Value', 'A ');
    }),
);

it.live(
    'writes beside a token through an input method',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads } = yield* openCase(EditorCases.selecting);
        const word = DeviceInput.compose('さん');
        yield* keys('{Tab}');
        yield* focused(page.getByRole('textbox', { name: 'Message' }));
        yield* word.begin;
        yield* word.end;
        yield* reads('Value', 'Ask [@Ada](person:ada)さん');
    }),
);

it.live(
    'offers what fits a word still being composed, and empties at once when it is sent',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(EditorCases.empty);
        yield* keys('{Tab}');
        yield* DeviceInput.compose('@al').begin;
        yield* reads('Offered', '*Alan');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Send' })));
        yield* reads('Sent', '@al');
        yield* reads('Value', '');
        yield* keys('b');
        yield* reads('Value', 'b');
    }),
);
