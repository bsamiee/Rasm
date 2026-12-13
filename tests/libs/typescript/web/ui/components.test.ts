import { assert, it } from '@effect/vitest';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { assertValidHtml } from '@rasm/testing/web/html';
import { DisplayAvatar } from '@rasm/web-ui/display/avatar';
import { Icon } from '@rasm/web-ui/display/icon';
import { Choice } from '@rasm/web-ui/form/choice';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { FormField } from '@rasm/web-ui/form/field';
import { Messages } from '@rasm/web-ui/messages';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { SkipLink } from '@rasm/web-ui/navigation/skip-link';
import { Effect, Match, Option, Result, Schema } from 'effect';
import { Component } from 'effect/ui';
import { Html, HtmlCommand, HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';
import { describe } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const LocalizedAvatar = Html.component({
    name: 'LocalizedAvatar',
    props: Schema.Struct({ name: Schema.String, locale: Schema.String }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => Messages.Locale(h, { props: { locale: new Intl.Locale(h.props.locale) }, view: (locale) => h.div.attrs(locale).children(DisplayAvatar(h, { props: { name: h.props.name } })) }),
});

const Shell = Html.component({ name: 'Shell', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => AppShell(h, { props: {}, slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }),
});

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

const Material = Choice.of(Schema.Struct({ id: Schema.Int, finish: Schema.String }));

const options = [
    { value: { id: 4, finish: 'matt' }, label: 'Limestone', description: 'Honed matte finish' },
    { value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: true },
    { value: { id: 9, finish: 'brushed' }, label: 'Steel' },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNonEmpty = Schema.decodeUnknownSync(Schema.NonEmptyString);

const attribute = (node: TestHost.TestNode, name: string) => decodeNonEmpty(node.attrs?.[name]);

const expectedChoiceOpen = Match.type<{ readonly _tag: 'SetOpen'; readonly open: boolean } | { readonly _tag: 'Changed' }>().pipe(
    Match.tag('SetOpen', ({ open }) => open),
    Match.tag('Changed', () => false),
    Match.exhaustive,
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('display and document structure', () => {
    it.effect.each([
        { name: 'ipek yılmaz', locale: 'tr', initials: 'İY', dir: 'ltr' },
        { name: 'e\u0301mile de gaulle', locale: 'fr', initials: 'E\u0301G', dir: 'ltr' },
        { name: 'علی رضایی', locale: 'fa', initials: 'عر', dir: 'rtl' },
    ])(
        'renders grapheme initials and locale direction for $name',
        Effect.fnUntraced(function* ({ name, locale, initials, dir }) {
            const play = yield* HtmlPlay.make(LocalizedAvatar, { name, locale });
            yield* play.expect(HtmlLocator.role('img', { name })).toHaveAccessibleName(name);
            yield* play.expect(Locator.attr('data-avatar-fallback')).toHaveText(initials);
            yield* play.expect(Locator.attr('lang', locale)).toHaveAttributes({ lang: locale, dir });
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'renders distinct icon forms including masks and directional indicators without announcing decorative art',
        Effect.fnUntraced(function* () {
            const symbol = yield* HtmlPlay.make(Icon, { icon: SpriteSymbol.make({ id: 'sheet-mark', viewBox: [-2, 3, 40, 15] }), label: 'Sheet mark' });
            yield* symbol.expect(HtmlLocator.role('img', { name: 'Sheet mark' })).toHaveAttributes({ viewBox: '-2 3 40 15', 'aria-hidden': false });
            yield* symbol.expect(Locator.tag('use')).toHaveAttribute('href', '#sheet-mark');
            const line = yield* HtmlPlay.make(Icon, { icon: [['path', { d: 'M 1 3 L 8 9', 'stroke-width': 3 }]], directional: true });
            yield* line.expect(Locator.tag('svg')).toHaveAttributes({ 'aria-hidden': 'true', 'data-directional': '', viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor' });
            yield* line.expect(Locator.tag('path')).toHaveAttributes({ d: 'M 1 3 L 8 9', 'stroke-width': '3' });
            yield* line.expect(HtmlLocator.role('img')).toBeAbsent();
            const mask = yield* HtmlPlay.make(Icon, { icon: Icon.Mask.make({ url: '/icons/pin.svg' }), label: 'Pinned' });
            yield* mask.expect(HtmlLocator.role('img', { name: 'Pinned' })).toHaveAttributes({ 'data-icon': '', 'data-icon-mask': '' });
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'connects the skip link to the focusable main landmark and encodes special fragment characters',
        Effect.fnUntraced(function* () {
            const shell = yield* HtmlPlay.make(Shell, {});
            const main = shell.root.get(HtmlLocator.role('main'));
            yield* shell.expect(HtmlLocator.role('main')).toHaveAttributes({ tabindex: '-1' });
            yield* shell.expect(HtmlLocator.role('link', { name: 'Skip to content' })).toHaveAttribute('href', `#${attribute(main, 'id')}`);
            yield* shell.expect(HtmlLocator.role('banner')).toHaveText('Project');
            yield* shell.expect(HtmlLocator.role('contentinfo')).toHaveText('Copyright');
            const skip = yield* HtmlPlay.make(SkipLink, { target: 'floor A#2' });
            yield* skip.expect(HtmlLocator.role('link')).toHaveAttribute('href', '#floor%20A%232');
        }, Effect.provide(TestHost.layer())),
    );
});

describe('accessible form controls', () => {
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
        'round trips typed radio choices with option descriptions and path rather than returning string indices',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Material, { label: 'Material', path: ['surface', 'material'], required: true, options, value: { id: 4, finish: 'matt' } });
            yield* play.expect(HtmlLocator.role('group', { name: 'Material' })).toExist();
            yield* play.expect(HtmlLocator.role('radio', { name: /Limestone/u })).toBeChecked();
            yield* play.expect(HtmlLocator.role('radio', { name: /Limestone/u })).toHaveAttribute('data-field-path', '["surface","material"]');
            yield* play.expect(Locator.attr('data-choice-description')).toHaveText('Honed matte finish');
            yield* play.expect(HtmlLocator.role('radio', { name: 'Marble' })).toBeDisabled();
            yield* play.expect(HtmlLocator.role('radio', { name: 'Steel' })).toBeChecked(false);
            yield* play.click(HtmlLocator.role('radio', { name: 'Steel' }));
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Changed', value: { id: 9, finish: 'brushed' } }]);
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
        'opens the select popup, renders option descriptions, marks disabled options, and emits the selected typed object',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Material, { label: 'Material', required: true, control: 'select', options, value: null, errors: ['Choose a finish'] });
            const select = HtmlLocator.role('combobox', { name: 'Material' });
            yield* play.expect(select).toHaveAttributes({ 'aria-required': 'true', 'aria-invalid': 'true', 'aria-expanded': 'false' });
            yield* play.click(select);
            yield* play.expect(select).toHaveAttribute('aria-expanded', 'true');
            const limestone = HtmlLocator.role('option', { name: /Limestone/u });
            const description = Locator.attr('data-choice-description');
            yield* play.expect(description).toHaveText('Honed matte finish');
            yield* play.expect(limestone).toHaveAttribute('aria-describedby', attribute(play.root.get(description), 'id'));
            yield* play.expect(HtmlLocator.role('option', { name: 'Marble' })).toHaveAttribute('aria-disabled', 'true');
            yield* play.click(HtmlLocator.role('option', { name: 'Steel' }));
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Changed', value: { id: 9, finish: 'brushed' } }]);
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'focuses a displayed validation summary and emits the exact selected error path',
        Effect.fnUntraced(function* () {
            const invalid = Schema.decodeUnknownResult(Schema.Struct({ guest: Schema.Struct({ age: Schema.Int }) }))({ guest: { age: 'young' } }).pipe(Result.flip, Result.getOrThrow);
            const play = yield* HtmlPlay.make(ErrorSummary, { issue: Option.some(invalid.issue), heading: 'Correct your reservation' });
            const alert = HtmlLocator.role('alert');
            yield* play.expect(alert).toBeFocused();
            yield* play.expect(HtmlLocator.role('heading', { name: 'Correct your reservation' })).toExist();
            yield* play.click(HtmlLocator.role('button', { name: /^guest › age · /u }));
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Selected', path: ['guest', 'age'] }]);
            play.root.setProps({ issue: Option.none() });
            yield* play.expect(alert).toBeAbsent();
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
        'server-renders AppShell and CustomField into valid HTML documents',
        Effect.fnUntraced(function* () {
            const shellHtml = yield* HtmlServer.renderToHtml(Shell, {});
            const fieldHtml = yield* HtmlServer.renderToHtml(CustomField, {});
            yield* assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Shell</title></head><body><!--app-html--></body></html>', shellHtml));
            yield* assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Field</title></head><body><!--app-html--></body></html>', fieldHtml));
        }, Effect.provide(TestHost.layer())),
    );

    it('exhaustively explores Choice open/changed states via Story.explore to closure', () => {
        const explored = Story.explore(
            Material,
            { label: 'Material', control: 'select', options, value: null },
            {
                messages: [
                    { _tag: 'SetOpen', open: true },
                    { _tag: 'SetOpen', open: false },
                    { _tag: 'Changed', value: { id: 9, finish: 'brushed' } },
                ],
                transition: ({ message, after }) => after.open === expectedChoiceOpen(message),
                depth: 4,
            },
        );
        assert.isTrue(explored.closed);
    });
});
