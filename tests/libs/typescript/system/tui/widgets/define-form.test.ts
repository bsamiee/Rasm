import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { mountTui } from '@rasm/tui/testing/mount-tui';
import { playTui } from '@rasm/tui/testing/play-tui';
import { defineForm } from '@rasm/tui/widgets/define-form';
import { Effect, Option, Predicate, Redacted, Schema } from 'effect';
import { Command } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;
const SUBMIT = { submit: 'Apply settings' } as const;

const field = (placeholder: string) =>
    Locator.make(`input ${placeholder}`, (root) =>
        Locator.tag('input')
            .all(root)
            .filter((node) => node.props?.['placeholder'] === placeholder),
    );

const EditorForm = defineForm({
    quantity: { label: 'Quantity', placeholder: 'Units', required: 'Quantity is required', schema: Schema.FiniteFromString },
    token: { label: 'Token', placeholder: 'Access token', required: 'Token is required', secret: true },
    limit: { label: 'Limit', placeholder: 'Optional limit', schema: Schema.FiniteFromString },
});

const PolicyForm = defineForm(
    {
        mode: { label: 'Mode', placeholder: 'Mode', required: 'Mode is required' },
        endpoint: { label: 'Endpoint', placeholder: 'URL', required: (values) => (values['mode'] === 'custom' ? 'Endpoint is required for custom mode' : false) },
        confirm: { label: 'Confirm', placeholder: 'Repeat mode', rules: [[(value, values) => value === values['mode'], 'Must match mode']] },
    },
    { mode: 'onBlur' },
);

const NameForm = defineForm({ name: { label: 'Name', placeholder: 'Project', required: 'Name required' } });

const Renamed = Schema.Option(Schema.Struct({ name: Schema.String }));

const Rename = Command.make('test/tui/Rename', {}, () => NameForm.open({ title: 'Rename', submit: 'Save' }));

const Project = OpenTui.component({ name: 'Project', model: Schema.Null, message: Renamed, events: Renamed }).make({ init: ($) => $.set(null).run(Rename.make()), update: ($, answer) => $.emit(answer), view: (h) => h.text('Settings') });

const ReleaseForm = defineForm({ channel: { label: 'Channel', required: 'Channel is required', schema: Schema.Literals(['stable', 'beta']), choices: { stable: 'Stable', beta: 'Beta' } }, notes: { label: 'Notes', placeholder: 'What changed', lines: 3 } });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Form', () => {
    it.effect(
        'walks its fields on Return and submits decoded, redacted, and absent values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(EditorForm, SUBMIT), STAGE);
            yield* root.expect(field('Units')).toBeFocused();
            yield* root.type('17');
            yield* press('return');
            yield* root.expect(field('Access token')).toBeFocused();
            yield* root.type('private-key');
            const secret = root.root.get(field('Access token'));
            assertTrue(secret._tag === 'Element');
            assert.strictEqual(secret.props['selectable'], false);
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

    it.effect.each([
        { name: 'a required field left empty', initial: {}, focused: 'Units' },
        { name: 'a required field it cannot decode', initial: { quantity: 'not a number', token: 'supplied' }, focused: 'Units' },
        { name: 'an optional field it cannot decode', initial: { quantity: '5', token: 'supplied', limit: 'nan' }, focused: 'Optional limit' },
    ])(
        'refuses $name and focuses it',
        Effect.fnUntraced(function* ({ initial, focused }) {
            const { root } = yield* playTui(OpenTuiPlay.make(EditorForm, { ...SUBMIT, initial }), STAGE);
            yield* root.click('Apply settings');
            yield* root.expect(field(focused)).toBeFocused();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'submits a supplied zero as a value in an optional field',
        Effect.fnUntraced(function* () {
            const { root } = yield* playTui(OpenTuiPlay.make(EditorForm, { ...SUBMIT, initial: { quantity: '5', token: 'supplied', limit: '0' } }), STAGE);
            yield* root.click('Apply settings');
            const [submitted, ...rest] = root.root.emitted;
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.deepStrictEqual([submitted.values.limit, rest], [Option.some(0), []]);
        }),
    );

    it.effect(
        'shows why a field is required once focus leaves it, where its condition holds',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(PolicyForm, { submit: 'Save' }), STAGE);
            yield* root.type('custom');
            yield* press('tab');
            yield* root.expect(field('URL')).toBeFocused();
            yield* press('tab');
            yield* root.expect(Locator.text('Endpoint is required for custom mode')).toExist();
        }),
    );

    it.effect(
        'refuses a field whose rule compares it with another',
        Effect.fnUntraced(function* () {
            const { root } = yield* playTui(OpenTuiPlay.make(PolicyForm, { submit: 'Save', initial: { mode: 'standard', confirm: 'other' } }), STAGE);
            yield* root.click('Save');
            yield* root.expect(Locator.text('Must match mode')).toExist();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'submits without a field whose condition does not hold',
        Effect.fnUntraced(function* () {
            const { root } = yield* playTui(OpenTuiPlay.make(PolicyForm, { submit: 'Save', initial: { mode: 'standard', confirm: 'standard' } }), STAGE);
            yield* root.click('Save');
            const [submitted] = root.root.emitted;
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.deepStrictEqual(submitted.values, { mode: 'standard', endpoint: Option.none(), confirm: Option.some('standard') });
        }),
    );

    it.effect(
        'cancels on Escape without its values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(EditorForm, { ...SUBMIT, initial: { quantity: '8', token: 'supplied' } }), STAGE);
            yield* press('escape');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Cancelled' }]);
        }),
    );

    it.effect(
        'chooses among the literals of a schema by arrow key and by click, and refuses to submit without a choice',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(ReleaseForm, { submit: 'Publish' }), STAGE);
            yield* root.click('Publish');
            yield* root.expect(Locator.text('Channel is required')).toExist();
            yield* press('right');
            yield* press('right');
            yield* root.click('Publish');
            yield* root.click('Stable');
            yield* root.click('Publish');
            assert.deepStrictEqual(
                root.root.emitted.map((event) => (event._tag === 'Submitted' ? event.values.channel : event)),
                ['beta', 'stable'],
            );
        }),
    );

    it.live(
        'keeps Return for a new line in a field of several lines',
        Effect.fnUntraced(function* () {
            const { press, type, frame } = yield* mountTui(ReleaseForm, { submit: 'Publish', initial: { channel: 'beta' } }, STAGE);
            yield* press('tab');
            yield* type('Faster');
            yield* press('return');
            yield* type('Smaller');
            const rows = (yield* frame).split('\n');
            assert.strictEqual(
                rows.findIndex((row) => row.includes('Smaller')),
                rows.findIndex((row) => row.includes('Faster')) + 1,
            );
        }),
    );

    it.effect.each([
        { name: 'the submitted values', key: 'return', expected: Option.some({ name: 'Atlas' }) },
        { name: 'nothing on Escape', key: 'escape', expected: Option.none() },
    ])(
        'answers an overlay with $name',
        Effect.fnUntraced(function* ({ key, expected }) {
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(Project, {}), STAGE);
            yield* overlay.type('Atlas');
            yield* press(key);
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [expected]);
        }),
    );
});
