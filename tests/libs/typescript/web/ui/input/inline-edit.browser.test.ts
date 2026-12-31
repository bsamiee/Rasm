import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { InlineEditCases } from '#/input/inline-edit.cases';

// --- [VALUES] --------------------------------------------------------------------------

const input = page.getByRole('textbox', { name: 'Title' });

// --- [FIXTURES] ------------------------------------------------------------------------

const text = (title: string) => page.getByRole('button', { name: `Title, ${title}` });

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const rename = Effect.fnUntraced(function* (title: string) {
    const opened = yield* openCase(InlineEditCases.title);
    yield* press('Title, Plan');
    yield* opened.expectFocus(input);
    yield* Effect.promise(() => userEvent.fill(input, title));
    return opened;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'restores the text on Escape, asks for nothing, and gives the focus back',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus, expectStatus } = yield* rename('Section');
        yield* keyboard('{Escape}');
        yield* expectFocus(text('Plan'));
        yield* expectStatus('Requested', '');
    }, Effect.scoped),
);

it.live(
    'waits in place for the answer, and shows the new text once it is accepted',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* rename('Section');
        yield* keyboard('{Enter}');
        yield* expectStatus('Requested', 'Section');
        yield* Effect.promise(() => expect.element(input).toHaveAttribute('aria-busy', 'true'));
        yield* press('Accept');
        yield* Effect.promise(() => expect.element(text('Section')).toBeVisible());
    }, Effect.scoped),
);

it.live(
    'keeps a refused text in its input with the reason',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* rename('Taken');
        yield* keyboard('{Enter}');
        yield* press('Refuse');
        yield* Effect.promise(() => expect.element(input).toHaveValue('Taken'));
        yield* Effect.promise(() => expect.element(input).toHaveAccessibleDescription('This name is taken'));
    }, Effect.scoped),
);
