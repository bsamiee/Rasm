import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { FormField } from '@rasm/web-ui/form/field';
import { Effect, Schema } from 'effect';
import { Component } from 'effect/ui';
import { Html, HtmlCommand, HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [MODELS] --------------------------------------------------------------------------

const CustomField = Html.component({ name: 'CustomField', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        FormField.Parts(h, {
            props: { label: 'Scale', description: 'Drawing scale ratio', path: ['sheet', 'scale'], required: true, errors: ['Required'] },
            view: (field) => field.root(h.div).children(field.label(h.label), field.description?.(h.p), field.error(h.div)?.children(field.errors.map((error) => h.p.key(error).children(error))), field.control(h.input).attrs({ type: 'text' })),
        }),
});

const NotesRef = Html.ref('FieldNotes', 'textarea');

const FocusedNotes = Html.component({ name: 'FocusedNotes', model: Schema.Null, message: Schema.Never }).make({
    init: ($) => $.set(null).run(HtmlCommand.focus(NotesRef, () => Component.noop)),
    update: ($) => $.model,
    view: (h) => FormField.Parts(h, { props: { label: 'Notes' }, view: (field) => field.root(h.div).children(field.label(h.label), field.control(h.textarea).ref(NotesRef)) }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNonEmpty = Schema.decodeUnknownSync(Schema.NonEmptyString);

const attribute = (node: TestHost.TestNode, name: string) => decodeNonEmpty(node.attrs?.[name]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { type: 'email' as const, tag: 'input' },
    { type: 'textarea' as const, tag: 'textarea' },
])(
    'labels and describes the $type field and emits edit and departure events',
    Effect.fnUntraced(function* ({ type, tag }) {
        const play = yield* HtmlPlay.make(FormField, { label: 'Contact', type, description: 'Used for delivery', path: ['guests', 2, 'contact'], name: 'contact', required: true, errors: ['Invalid address'], value: 'old' });
        const control = HtmlLocator.role('textbox', { name: 'Contact' });
        yield* play.expect(control).toHaveAttributes({ 'aria-invalid': 'true', required: '', 'data-field-path': '["guests",2,"contact"]', name: 'contact' });
        yield* play.expect(control).toHaveValue('old');
        const node = play.root.get(control);
        assert.deepStrictEqual(node.tag, tag);
        const descriptions = attribute(node, 'aria-describedby').split(' ');
        assert.sameMembers(descriptions, [attribute(play.root.get(Locator.attr('data-field-description')), 'id'), attribute(play.root.get(Locator.attr('data-field-error')), 'id')]);
        yield* play.focus(control);
        yield* play.type(control, 'new@example.test');
        yield* play.blur(control);
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Edited', value: 'new@example.test' }, { _tag: 'Left' }]);
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'attaches a typed ref to textarea controls as well as inputs',
    Effect.fnUntraced(function* () {
        const partsPlay = yield* HtmlPlay.make(FocusedNotes, {});
        const partsControl = HtmlLocator.role('textbox', { name: 'Notes' });
        assert.strictEqual(partsPlay.root.get(partsControl).tag, 'textarea');
        yield* partsPlay.expect(partsControl).toBeFocused();

        const fieldPlay = yield* HtmlPlay.make(FormField, { label: 'Notes', type: 'textarea', ref: NotesRef, value: 'Initial' });
        const fieldControl = HtmlLocator.role('textbox', { name: 'Notes' });
        assert.strictEqual(fieldPlay.root.get(fieldControl).tag, 'textarea');
        yield* fieldPlay.expect(fieldControl).toHaveValue('Initial');
        yield* fieldPlay.type(fieldControl, 'Updated');
        assert.deepStrictEqual(fieldPlay.root.emitted, [{ _tag: 'Edited', value: 'Updated' }]);
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'composes Field.Parts directly with label, description, error, and control attributes',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(CustomField, {});
        const input = HtmlLocator.role('textbox', { name: 'Scale' });
        yield* play.expect(input).toHaveAttributes({ 'data-field-control': '', 'data-field-path': '["sheet","scale"]', required: '', 'aria-invalid': 'true' });
        yield* play.expect(Locator.attr('data-field-description')).toHaveText('Drawing scale ratio');
        yield* play.expect(HtmlLocator.role('alert')).toHaveText('Required');
    }, Effect.provide(TestHost.layer())),
);

it.live(
    'server-renders CustomField into a valid HTML document',
    Effect.fnUntraced(function* () {
        const fieldHtml = yield* HtmlServer.renderToHtml(CustomField, {});
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Field</title></head><body><!--app-html--></body></html>', fieldHtml));
    }, Effect.provide(TestHost.layer())),
);
