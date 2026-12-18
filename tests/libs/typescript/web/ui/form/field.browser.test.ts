import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { FormField } from '@rasm/web-ui/form/field';
import { Effect, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlServer } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------


// --- [MODELS] --------------------------------------------------------------------------

const FormScopeRef = Html.ref('BrowserFormScope', 'div');

const NotesRef = Html.ref('BrowserNotesTextarea', 'textarea');

const FormMessage = UiSchema.TaggedEnum({ EditedNotes: { value: Schema.String } });

const FormSurface = Html.component({ name: 'FormSurface', model: Schema.Struct({ notes: Schema.String }), message: FormMessage }).make({
    init: ($) => $.set({ notes: 'Initial' }).run(FormField.Focus.make({ ref: FormScopeRef, path: ['notes'] })),
    update: { EditedNotes: ($, { value }) => $.evolve({ notes: value }) },
    view: (h, model) =>
        h.div
            .ref(FormScopeRef)
            .children(FormField(h, { props: { label: 'Project notes', description: 'Shown on sheet header', path: ['notes'], required: true, type: 'textarea', ref: NotesRef, value: model.notes }, onEmit: { Edited: ({ value }) => FormMessage.EditedNotes({ value }), Left: () => undefined } })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const createMainContainer = Effect.acquireRelease(
    Effect.sync(() => {
        const main = document.createElement('main');
        document.body.append(main);
        return main;
    }),
    (main) =>
        Effect.sync(() => {
            main.remove();
        }),
);

const queryHtml = (root: ParentNode, selector: string) => Effect.fromOption(Option.fromNullishOr(root.querySelector(selector)).pipe(Option.filter((node): node is HTMLElement => node instanceof HTMLElement)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'focuses Field textarea, edits value, passes axe-core, and renders valid HTML',
    Effect.fnUntraced(function* () {
        const formContainer = yield* createMainContainer;
        yield* BrowserHost.mountEffect(FormSurface, {}, formContainer, { head: false });
        const textarea = yield* queryHtml(formContainer, 'textarea');

        yield* Effect.promise(() => expect.poll(() => document.activeElement === textarea).toBe(true));
        yield* Accessibility.assert(formContainer);

        yield* Effect.promise(() => userEvent.type(page.getByRole('textbox', { name: 'Project notes' }), ' updated'));
        yield* Effect.promise(() => expect.poll(() => formContainer.querySelector('textarea')?.value).toBe('Initial updated'));

        const renderedForm = yield* HtmlServer.renderToHtml(FormSurface, {});
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Field Browser Suite</title></head><body><!--app-html--></body></html>', renderedForm));
    }, Effect.scoped),
);

it.effect(
    'hydrates FormSurface via Ssr.ssr',
    Effect.fnUntraced(
        function* () {
            const formSsr = yield* Ssr.ssr(FormSurface, {});
            assert.include(formSsr.adopted, '/FormSurface');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
