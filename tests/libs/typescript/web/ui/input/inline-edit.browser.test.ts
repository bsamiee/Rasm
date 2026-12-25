import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { InlineEditCases } from '#/input/inline-edit.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const input = page.getByRole('textbox', { name: 'Title' });

const text = (title: string) => page.getByRole('button', { name: `Title, ${title}` });

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const rename = Effect.fnUntraced(function* (title: string) {
    const opened = yield* openCase(InlineEditCases.title);
    yield* press('Title, Plan');
    yield* opened.focused(input);
    yield* Effect.promise(() => userEvent.fill(input, title));
    return opened;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'restores the text on Escape, asks for nothing, and gives the focus back',
    Effect.fnUntraced(function* () {
        const { keys, focused, reads } = yield* rename('Section');
        yield* keys('{Escape}');
        yield* focused(text('Plan'));
        yield* reads('Requested', '');
    }, Effect.scoped),
);

it.live(
    'waits in place for the answer, and shows the new text once it is accepted',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* rename('Section');
        yield* keys('{Enter}');
        yield* reads('Requested', 'Section');
        yield* Effect.promise(() => expect.element(input).toHaveAttribute('aria-busy', 'true'));
        yield* press('Accept');
        yield* Effect.promise(() => expect.element(text('Section')).toBeVisible());
    }, Effect.scoped),
);

it.live(
    'keeps a refused text in its input with the reason',
    Effect.fnUntraced(function* () {
        const { keys } = yield* rename('Taken');
        yield* keys('{Enter}');
        yield* press('Refuse');
        yield* Effect.promise(() => expect.element(input).toHaveValue('Taken'));
        yield* Effect.promise(() => expect.element(input).toHaveAccessibleDescription('This name is taken'));
    }, Effect.scoped),
);
