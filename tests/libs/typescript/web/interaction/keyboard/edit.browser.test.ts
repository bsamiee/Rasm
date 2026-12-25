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
    yield* opened.keys('{Tab}{Enter}');
    yield* opened.focused(note);
    return {
        ...opened,
        retype: (field: typeof note, text: string) =>
            Effect.andThen(
                Effect.promise(() => userEvent.click(field, { clickCount: 3 })),
                opened.keys(text),
            ),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'commits on Enter in a field, and in text of several lines on Ctrl with Enter alone',
    Effect.fnUntraced(function* () {
        const { chord, focused, keys, reads, retype } = yield* open();
        yield* retype(note, 'Plan');
        yield* keys('{Enter}2');
        yield* chord('{Enter}');
        yield* reads('Saved', 'A-101 Plan\n2');
        yield* focused(edit('A-101'));
        yield* keys('{Enter}');
        yield* focused(note);
        yield* retype(number, 'A-102');
        yield* keys('{Enter}');
        yield* reads('Saved', 'A-102 Plan\n2');
    }),
);

it.live(
    'reverts on Escape and gives focus back',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads, retype } = yield* open();
        yield* retype(note, 'Section');
        yield* keys('{Escape}');
        yield* reads('Saved', 'A-101 Plan');
        yield* focused(edit('A-101'));
    }),
);

it.live(
    'goes to the field refused, past those before it',
    Effect.fnUntraced(function* () {
        const { chord, focused, retype } = yield* open();
        yield* retype(number, '101');
        yield* Effect.promise(() => userEvent.click(note));
        yield* chord('{Enter}');
        yield* focused(number);
    }),
);
