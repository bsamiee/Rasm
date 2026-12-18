import { assert, it } from '@effect/vitest';
import { Choice } from '@rasm/web-ui/form/choice';
import { Effect, Schema } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const options = [
    { value: { id: 4, finish: 'matt' }, label: 'Limestone', description: 'Honed matte finish' },
    { value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: true },
    { value: { id: 9, finish: 'brushed' }, label: 'Steel' },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Material = Choice.of(Schema.Struct({ id: Schema.Int, finish: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'emits the typed value of the radio clicked and describes, disables and checks options by theirs',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Material, { label: 'Material', path: ['surface', 'material'], required: true, options, value: { id: 4, finish: 'matt' } });
        yield* play.expect(HtmlLocator.role('group', { name: 'Material' })).toExist();
        yield* play.expect(HtmlLocator.role('radio', { name: /Limestone/v })).toBeChecked();
        yield* play.expect(HtmlLocator.role('radio', { name: /Limestone/v })).toHaveAttribute('data-field-path', '["surface","material"]');
        yield* play.expect(Locator.attr('data-choice-description')).toHaveText('Honed matte finish');
        yield* play.expect(HtmlLocator.role('radio', { name: 'Marble' })).toBeDisabled();
        yield* play.expect(HtmlLocator.role('radio', { name: 'Steel' })).toBeChecked(false);
        yield* play.click(HtmlLocator.role('radio', { name: 'Steel' }));
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Changed', value: { id: 9, finish: 'brushed' } }]);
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
        const limestone = HtmlLocator.role('option', { name: /Limestone/v });
        const description = Locator.attr('data-choice-description');
        yield* play.expect(description).toHaveText('Honed matte finish');
        yield* play.expect(limestone).toHaveAttribute('aria-describedby', yield* Schema.decodeUnknownEffect(Schema.NonEmptyString)(play.root.get(description).attrs?.['id']));
        yield* play.expect(HtmlLocator.role('option', { name: 'Marble' })).toHaveAttribute('aria-disabled', 'true');
        yield* play.click(HtmlLocator.role('option', { name: 'Steel' }));
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Changed', value: { id: 9, finish: 'brushed' } }]);
    }, Effect.provide(TestHost.layer())),
);
