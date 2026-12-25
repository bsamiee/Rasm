import { it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { EditCases } from '#/keyboard/edit.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const note = page.getByRole('textbox', { name: 'Note' });

const number = page.getByRole('textbox', { name: 'Number' });

const edit = (sheet: string) => page.getByRole('button', { name: `Edit ${sheet}` });

const open = Effect.fnUntraced(function* () {
    const opened = yield* openCase(EditCases.reading);
    yield* opened.keyboard('{Tab}{Enter}');
    yield* opened.expectFocus(note);
    return {
        ...opened,
        retype: (field: typeof note, text: string) =>
            Effect.andThen(
                Effect.promise(() => userEvent.click(field, { clickCount: 3 })),
                opened.keyboard(text),
            ),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'commits on Enter in a field, and in text of several lines on Ctrl with Enter alone',
    Effect.fnUntraced(function* () {
        const { pressShortcut, expectFocus, keyboard, expectStatus, retype } = yield* open();
        yield* retype(note, 'Plan');
        yield* keyboard('{Enter}2');
        yield* pressShortcut('{Enter}');
        yield* expectStatus('Saved', 'A-101 Plan\n2');
        yield* expectFocus(edit('A-101'));
        yield* keyboard('{Enter}');
        yield* expectFocus(note);
        yield* retype(number, 'A-102');
        yield* keyboard('{Enter}');
        yield* expectStatus('Saved', 'A-102 Plan\n2');
    }),
);

it.live(
    'reverts on Escape and gives focus back',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus, retype } = yield* open();
        yield* retype(note, 'Section');
        yield* keyboard('{Escape}');
        yield* expectStatus('Saved', 'A-101 Plan');
        yield* expectFocus(edit('A-101'));
    }),
);

it.live(
    'goes to the field refused, past those before it',
    Effect.fnUntraced(function* () {
        const { pressShortcut, expectFocus, retype } = yield* open();
        yield* retype(number, '101');
        yield* Effect.promise(() => userEvent.click(note));
        yield* pressShortcut('{Enter}');
        yield* expectFocus(number);
    }),
);
