import { assert, it } from '@effect/vitest';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Avatar } from '@rasm/web-ui/display/avatar';
import { Icon } from '@rasm/web-ui/display/icon';
import { Progress } from '@rasm/web-ui/display/progress';
import { Skeleton } from '@rasm/web-ui/display/skeleton';
import { Choice } from '@rasm/web-ui/form/choice';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { Field } from '@rasm/web-ui/form/field';
import { Messages } from '@rasm/web-ui/messages';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { SkipLink } from '@rasm/web-ui/navigation/skip-link';
import { Effect, Option, Result, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';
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
    view: (h) => Messages.Locale(h, { props: { locale: new Intl.Locale(h.props.locale) }, view: (locale) => h.div.attrs(locale).children(Avatar(h, { props: { name: h.props.name } })) }),
});

const Loading = Html.component({
    name: 'Loading',
    props: Schema.Struct({ loading: Schema.Boolean }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => Skeleton(h, { props: h.props, view: (parts) => parts.root(h.div).children(h.button('Open drawing')) }),
});

const Shell = Html.component({ name: 'Shell', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => AppShell(h, { slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }),
});

const Material = Choice.of(Schema.Struct({ id: Schema.Int, finish: Schema.String }));

const options = [
    { value: { id: 4, finish: 'matt' }, label: 'Limestone' },
    { value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: true },
    { value: { id: 9, finish: 'brushed' }, label: 'Steel' },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const attribute = (node: TestHost.TestNode, name: string) => Schema.decodeUnknownSync(Schema.NonEmptyString)(node.attrs?.[name]);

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
        'renders distinct icon forms without announcing decorative art',
        Effect.fnUntraced(function* () {
            const symbol = yield* HtmlPlay.make(Icon, { icon: SpriteSymbol.make({ id: 'sheet-mark', viewBox: [-2, 3, 40, 15] }), label: 'Sheet mark' });
            yield* symbol.expect(HtmlLocator.role('img', { name: 'Sheet mark' })).toHaveAttributes({ viewBox: '-2 3 40 15', 'aria-hidden': false });
            yield* symbol.expect(Locator.tag('use')).toHaveAttribute('href', '#sheet-mark');
            const line = yield* HtmlPlay.make(Icon, { icon: [['path', { d: 'M 1 3 L 8 9', 'stroke-width': 3 }]] });
            yield* line.expect(Locator.tag('svg')).toHaveAttributes({ 'aria-hidden': 'true', viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor' });
            yield* line.expect(Locator.tag('path')).toHaveAttributes({ d: 'M 1 3 L 8 9', 'stroke-width': '3' });
            yield* line.expect(HtmlLocator.role('img')).toBeAbsent();
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'represents unknown progress as indeterminate and reports meter extrema accessibly',
        Effect.fnUntraced(function* () {
            const progress = yield* HtmlPlay.make(Progress, { label: 'Exporting', value: null, min: 20, max: 80 });
            yield* progress.expect(HtmlLocator.role('progressbar', { name: 'Exporting' })).toHaveAttributes({ 'aria-valuemin': '20', 'aria-valuemax': '80', 'aria-valuenow': false });
            const meter = yield* HtmlPlay.make(Progress.Meter, { label: 'Storage', min: 10, max: 90, value: 120, valueText: 'Full' });
            yield* meter.expect(HtmlLocator.role('meter', { name: 'Storage' })).toHaveAttributes({ 'aria-valuemin': '10', 'aria-valuemax': '90', 'aria-valuenow': '90', 'aria-valuetext': 'Full' });
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'removes skeleton content from accessibility and interaction while loading',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Loading, { loading: true });
            yield* play.expect(Locator.attr('data-skeleton')).toHaveAttributes({ inert: '', 'aria-hidden': 'true' });
            yield* play.expect(HtmlLocator.role('button', { name: 'Open drawing' })).toBeAbsent();
            play.root.setProps({ loading: false });
            yield* play.expect(HtmlLocator.role('button', { name: 'Open drawing' })).toHaveAccessibleName('Open drawing');
            yield* play.expect(Locator.attr('data-skeleton')).toBeAbsent();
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
            const play = yield* HtmlPlay.make(Field, { label: 'Contact', type, description: 'Used for delivery', path: ['guests', 2, 'contact'], name: 'contact', required: true, errors: ['Invalid address'], value: 'old' });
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
        'round trips typed radio choices rather than returning string indices',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Material, { label: 'Material', required: true, options, value: { id: 4, finish: 'matt' } });
            yield* play.expect(HtmlLocator.role('group', { name: 'Material' })).toExist();
            yield* play.expect(HtmlLocator.role('radio', { name: 'Limestone' })).toBeChecked();
            yield* play.expect(HtmlLocator.role('radio', { name: 'Marble' })).toBeDisabled();
            yield* play.expect(HtmlLocator.role('radio', { name: 'Steel' })).toBeChecked(false);
            yield* play.click(HtmlLocator.role('radio', { name: 'Steel' }));
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Changed', value: { id: 9, finish: 'brushed' } }]);
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'represents the empty select with an unselectable placeholder and emits the selected object',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Material, { label: 'Material', required: true, control: 'select', options, value: null, errors: ['Choose a finish'] });
            const select = HtmlLocator.role('combobox', { name: 'Material' });
            yield* play.expect(select).toHaveAttributes({ required: '', 'aria-invalid': 'true' });
            yield* play.expect(select).toHaveValue('');
            yield* play.expect(Locator.attr('value', '')).toHaveAttributes({ disabled: '', hidden: '' });
            yield* play.expect(HtmlLocator.role('option', { name: 'Marble' })).toBeDisabled();
            yield* play.change(select, '2');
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
});
