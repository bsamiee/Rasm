import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { FormField } from '@rasm/web-ui/form/field';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const Scope = Html.ref('NotesScope', 'div');

const Notes = Html.ref('Notes', 'textarea');

const Message = UiSchema.TaggedEnum({ Edited: { value: Schema.String } });

const NotesForm = Html.component({ name: 'NotesForm', model: Schema.Struct({ notes: Schema.String }), message: Message }).make({
    init: ($) => $.set({ notes: 'Initial' }).run(FormField.Focus.make({ ref: Scope, path: ['notes'] })),
    update: { Edited: ($, { value }) => $.evolve({ notes: value }) },
    view: (h, { notes }) => h.div.ref(Scope).children(FormField(h, { props: { label: 'Project notes', description: 'Shown on sheet header', path: ['notes'], required: true, type: 'textarea', ref: Notes, value: notes }, onEmit: { Edited: (event) => Message.Edited(event), Left: () => undefined } })),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'focuses the field at a requested path and keeps each typed character in order',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(NotesForm, {}, container, { head: false });
        const textarea = page.getByRole('textbox', { name: 'Project notes' });
        yield* Effect.promise(() => expect.element(textarea).toHaveFocus());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => userEvent.type(textarea, ' updated'));
        yield* Effect.promise(() => expect.element(textarea).toHaveValue('Initial updated'));
    }),
);

it.effect(
    'server-renders valid HTML that hydrates without being replaced',
    Effect.fnUntraced(function* () {
        const { html, adopted } = yield* Ssr.ssr(NotesForm, {});
        yield* validateHtml(`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Notes</title></head><body>${html}</body></html>`);

        assert.include(adopted, '/NotesForm');
    }, Effect.provide(TestHost.layer())),
);
