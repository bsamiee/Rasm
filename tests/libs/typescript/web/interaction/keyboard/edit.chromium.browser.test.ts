import { expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { EditCases } from '#/keyboard/edit.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'leaves Enter to the candidate of an input method',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus } = yield* openCase(EditCases.reading);
        const note = page.getByRole('textbox', { name: 'Note' });
        const word = DeviceInput.compose('図面');
        yield* keyboard('{Tab}{Enter}');
        yield* pressShortcut('a');
        yield* word.begin;
        yield* pressShortcut('{Enter}');
        yield* Effect.promise(() => expect.element(note).toHaveValue('図面'));
        yield* word.end;
        yield* expectStatus('Saved', 'A-101 Plan');
        yield* Effect.sleep('100 millis');
        yield* pressShortcut('{Enter}');
        yield* expectStatus('Saved', 'A-101 図面');
    }),
);
