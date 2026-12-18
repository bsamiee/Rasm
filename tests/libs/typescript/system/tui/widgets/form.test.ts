import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { TuiHarness } from '@rasm/tui/harness';
import type { Overlay } from '@rasm/tui/overlay';
import { Form } from '@rasm/tui/widgets/form';
import { Effect, Option, Predicate, Redacted, Schema } from 'effect';
import { Command, Component } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;
const SUBMIT = { submit: 'Apply settings' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const field = (placeholder: string) =>
    Locator.make(`input ${placeholder}`, (root) =>
        Locator.tag('input')
            .all(root)
            .filter((node) => node.props?.['placeholder'] === placeholder),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorForm = Form.make({
    quantity: { label: 'Quantity', placeholder: 'Units', required: 'Quantity is required', schema: Schema.FiniteFromString },
    token: { label: 'Token', placeholder: 'Access token', required: 'Token is required', secret: true },
    limit: { label: 'Limit', placeholder: 'Optional limit', schema: Schema.FiniteFromString },
});

const PolicyForm = Form.make(
    {
        mode: { label: 'Mode', placeholder: 'Mode', required: 'Mode is required' },
        endpoint: { label: 'Endpoint', placeholder: 'URL', required: (values) => (values['mode'] === 'custom' ? 'Endpoint is required for custom mode' : false) },
        confirm: { label: 'Confirm', placeholder: 'Repeat mode', rules: [[(value, values) => value === values['mode'], 'Must match mode']] },
    },
    { mode: 'onBlur' },
);

const RunFormResult = Schema.Option(Schema.Struct({ name: Schema.String }));

class OpenRunForm extends Command.Service<OpenRunForm>()('test/tui/OpenRunForm', { success: RunFormResult }) {}

const FormRunCase = Component.provide(
    OpenTui.component({ name: 'FormRunCase', model: Schema.Null, message: RunFormResult, events: RunFormResult }).make({ init: ($) => $.set(null).run(OpenRunForm.make()), update: ($, answer) => $.emit(answer), view: (h) => h.text('Settings') }),
    OpenRunForm.toLayer(Effect.map(Effect.context<Overlay>(), (context) => () => Form.run({ title: 'Rename', submit: 'Save', fields: { name: { label: 'Name', placeholder: 'Project', required: 'Name required' } } }).pipe(Effect.provideContext(context)))),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Form', () => {
    it.effect(
        'walks its fields on Return and submits decoded, redacted, and absent values',
        Effect.fnUntraced(function* () {
            const { root, press, type } = yield* TuiHarness.play(EditorForm, SUBMIT, STAGE);
            yield* root.expect(field('Units')).toBeFocused();
            yield* type('17');
            yield* press('return');
            yield* root.expect(field('Access token')).toBeFocused();
            yield* type('private-key');
            yield* press('return');
            yield* root.expect(field('Optional limit')).toBeFocused();
            yield* press('return');
            const [submitted, ...rest] = root.root.emitted;
            assert.deepStrictEqual(rest, []);
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            const { quantity, token, limit } = submitted.values;
            assert.deepStrictEqual({ quantity, limit }, { quantity: 17, limit: Option.none() });
            assert.strictEqual(Redacted.value(token), 'private-key');
        }),
    );

    it.effect(
        'keeps a secret out of terminal selection',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(EditorForm, SUBMIT, STAGE);
            const secret = root.root.get(field('Access token'));
            assertTrue(secret._tag === 'Element');
            assert.strictEqual(secret.props['selectable'], false);
        }),
    );

    it.effect.each([
        { name: 'a required field left empty', initial: {}, focused: 'Units' },
        { name: 'a required field it cannot decode', initial: { quantity: 'not a number', token: 'supplied' }, focused: 'Units' },
        { name: 'an optional field it cannot decode', initial: { quantity: '5', token: 'supplied', limit: 'nan' }, focused: 'Optional limit' },
    ])(
        'refuses $name and focuses it',
        Effect.fnUntraced(function* ({ initial, focused }) {
            const { root } = yield* TuiHarness.play(EditorForm, { ...SUBMIT, initial }, STAGE);
            yield* root.click('Apply settings');
            yield* root.expect(field(focused)).toBeFocused();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'decodes an optional field that is filled',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(EditorForm, { ...SUBMIT, initial: { quantity: '5', token: 'supplied', limit: '42' } }, STAGE);
            yield* root.click('Apply settings');
            const [submitted] = root.root.emitted;
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.deepStrictEqual(submitted.values.limit, Option.some(42));
        }),
    );

    it.effect(
        'shows why a field is required once it blurs, where its condition holds',
        Effect.fnUntraced(function* () {
            const { root, press, type } = yield* TuiHarness.play(PolicyForm, { submit: 'Save' }, STAGE);
            yield* type('custom');
            yield* press('tab');
            yield* root.expect(field('URL')).toBeFocused();
            yield* root.fire(field('URL'), 'blur');
            yield* root.expect(Locator.text('Endpoint is required for custom mode')).toExist();
        }),
    );

    it.effect(
        'refuses a field whose rule compares it with another',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(PolicyForm, { submit: 'Save', initial: { mode: 'standard', confirm: 'other' } }, STAGE);
            yield* root.click('Save');
            yield* root.expect(Locator.text('Must match mode')).toExist();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'submits without a field whose condition does not hold',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(PolicyForm, { submit: 'Save', initial: { mode: 'standard', confirm: 'standard' } }, STAGE);
            yield* root.click('Save');
            const [submitted] = root.root.emitted;
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.deepStrictEqual(submitted.values, { mode: 'standard', endpoint: Option.none(), confirm: Option.some('standard') });
        }),
    );

    it.effect(
        'cancels on Escape without its values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(EditorForm, { ...SUBMIT, initial: { quantity: '8', token: 'supplied' } }, STAGE);
            yield* press('escape');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Cancelled' }]);
        }),
    );

    it.effect.each([
        { name: 'the submitted values', key: 'return', expected: Option.some({ name: 'Atlas' }) },
        { name: 'nothing on Escape', key: 'escape', expected: Option.none() },
    ])(
        'answers an overlay with $name',
        Effect.fnUntraced(function* ({ key, expected }) {
            const { root, overlay, press } = yield* TuiHarness.play(FormRunCase, {}, STAGE);
            yield* overlay.type('Atlas');
            yield* press(key);
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [expected]);
        }),
    );
});
