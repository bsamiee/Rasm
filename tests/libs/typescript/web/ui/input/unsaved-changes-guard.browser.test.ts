import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Deferred, Effect, MutableRef, Option } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { Server } from '#/input/schema-form.cases';
import { UnsavedChangesGuardCases } from '#/input/unsaved-changes-guard.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const customer = page.getByRole('textbox', { name: 'Customer' });

const members = page.getByRole('heading', { name: 'Members page' });

const question = page.getByRole('alertdialog', { name: 'Leave without saving?' });

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const leaveAfterTyping = Effect.fnUntraced(function* (name: string) {
    yield* openCase(UnsavedChangesGuardCases.order);
    yield* Effect.promise(() => userEvent.fill(customer, name));
    yield* press('Members');
    yield* Effect.promise(() => question.findElement());
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'leaves a page nobody edited without a question',
    Effect.fnUntraced(function* () {
        yield* openCase(UnsavedChangesGuardCases.order);
        yield* press('Members');
        yield* Effect.promise(() => expect.element(members).toBeVisible());
    }, Effect.scoped),
);

it.live.each([
    { state: UnsavedChangesGuardCases.order, description: '' },
    { state: UnsavedChangesGuardCases.titled, description: 'Order 12' },
])(
    'names the form that holds the changes by its title, "$description", and never by an identifier',
    Effect.fnUntraced(function* ({ state, description }) {
        yield* openCase(state);
        yield* Effect.promise(() => userEvent.fill(customer, 'Eve'));
        yield* press('Members');
        yield* Effect.promise(() => expect.element(question).toHaveAccessibleDescription(description));
        yield* press('Stay');
    }, Effect.scoped),
);

it.live(
    'keeps what a person typed when they stay, and lets it go when they leave without saving',
    Effect.fnUntraced(function* () {
        yield* leaveAfterTyping('Eve');
        yield* press('Stay');
        yield* Effect.promise(() => expect.element(question).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(customer).toHaveValue('Eve'));
        yield* press('Members');
        yield* press('Leave without saving');
        yield* Effect.promise(() => expect.element(members).toBeVisible());
    }, Effect.scoped),
);

it.live(
    'leaves once the save has been answered, and not before',
    Effect.fnUntraced(function* () {
        yield* leaveAfterTyping('Eve');
        yield* press('Save and leave');
        yield* Effect.promise(() => expect.poll(() => Option.isSome(MutableRef.get(Server.answer))).toBe(true));

        expect(members.query()).toBeNull();

        yield* Option.match(MutableRef.get(Server.answer), { onNone: () => Effect.void, onSome: Deferred.succeed({ ...Server.stored, customer: 'Eve' }) });
        yield* Effect.promise(() => expect.element(members).toBeVisible());
    }, Effect.scoped),
);

it.live(
    'stays on a form that breaks a rule, with the text a person typed',
    Effect.fnUntraced(function* () {
        yield* leaveAfterTyping('');
        yield* press('Save and leave');
        yield* Effect.promise(() => expect.element(question).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(customer).toBeInvalid());

        expect(members.query()).toBeNull();
    }, Effect.scoped),
);
