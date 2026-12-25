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
        const { chord, keys, reads } = yield* openCase(EditCases.reading);
        const note = page.getByRole('textbox', { name: 'Note' });
        const word = DeviceInput.compose('図面');
        yield* keys('{Tab}{Enter}');
        yield* chord('a');
        yield* word.begin;
        yield* chord('{Enter}');
        yield* Effect.promise(() => expect.element(note).toHaveValue('図面'));
        yield* word.end;
        yield* reads('Saved', 'A-101 Plan');
        yield* Effect.sleep('100 millis');
        yield* chord('{Enter}');
        yield* reads('Saved', 'A-101 図面');
    }),
);
