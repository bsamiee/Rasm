import { expect, it, vi } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ChoicesCases } from '#/kit/choices.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'filters while an Android keyboard still composes the word',
    Effect.fnUntraced(function* () {
        vi.spyOn(navigator, 'userAgent', 'get').mockReturnValue('Mozilla/5.0 (Linux; Android 16; Pixel 10)');
        yield* openCase(ChoicesCases.field);
        yield* Effect.promise(() => userEvent.click(page.getByRole('combobox', { name: 'Fruit' })));
        yield* DeviceInput.compose('blu').begin;
        yield* Effect.promise(() =>
            expect
                .poll(() =>
                    page
                        .getByRole('option')
                        .elements()
                        .map(({ textContent }) => textContent),
                )
                .toStrictEqual(['Blueberry']),
        );
    }),
);
