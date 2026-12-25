import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { defineForm } from '@rasm/tui/widgets/define-form';
import { Array, Effect, Option, Predicate, Record, Redacted, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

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

const ReleaseForm = defineForm({
    channel: { label: 'Channel', required: 'Channel is required', schema: Schema.Literals(['stable', 'beta']), choices: { stable: 'Stable', beta: 'Beta' } },
    pace: { label: 'Pace', schema: Schema.Literals(['fast', 'slow']), choices: { fast: 'Fast', slow: 'Slow' } },
    notes: { label: 'Notes', placeholder: 'What changed', lines: 3 },
});

const FIELDS = ['Region', ...Array.makeBy(7, (index) => `Field ${index}`)];

const LongForm = defineForm({ region: { label: 'Region', schema: Schema.Literals(['r0', 'r1', 'r2', 'r3', 'r4', 'r5', 'r6', 'r7', 'r8']), choices: { r7: 'Region 7' } }, ...Record.fromEntries(Array.makeBy(7, (index) => [`field${index}`, { label: `Field ${index}` }])) });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Form', () => {
    it.effect(
        'walks its fields on Return and submits decoded, redacted, and absent values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TestApp.headless(OpenTuiPlay.make(EditorForm, SUBMIT));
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
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(EditorForm, { ...SUBMIT, initial }));
            yield* root.click('Apply settings');
            yield* root.expect(field(focused)).toBeFocused();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'submits a supplied zero as a value in an optional field',
        Effect.fnUntraced(function* () {
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(EditorForm, { ...SUBMIT, initial: { quantity: '5', token: 'supplied', limit: '0' } }));
            yield* root.click('Apply settings');
            const [submitted, ...rest] = root.root.emitted;
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.deepStrictEqual([submitted.values.limit, rest], [Option.some(0), []]);
        }),
    );

    it.effect(
        'shows why a field is required once focus leaves it, where its condition holds',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TestApp.headless(OpenTuiPlay.make(PolicyForm, { submit: 'Save' }));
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
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(PolicyForm, { submit: 'Save', initial: { mode: 'standard', confirm: 'other' } }));
            yield* root.click('Save');
            yield* root.expect(Locator.text('Must match mode')).toExist();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'submits without a field whose condition does not hold',
        Effect.fnUntraced(function* () {
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(PolicyForm, { submit: 'Save', initial: { mode: 'standard', confirm: 'standard' } }));
            yield* root.click('Save');
            const [submitted] = root.root.emitted;
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.deepStrictEqual(submitted.values, { mode: 'standard', endpoint: Option.none(), confirm: Option.some('standard') });
        }),
    );

    it.effect(
        'cancels on Escape without its values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TestApp.headless(OpenTuiPlay.make(EditorForm, { ...SUBMIT, initial: { quantity: '8', token: 'supplied' } }));
            yield* press('escape');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Cancelled' }]);
        }),
    );

    it.live.each([
        { width: 80, height: 24, depth: 24 },
        { width: 60, height: 16, depth: 8 },
        { width: 30, height: 9, depth: undefined },
    ] as const)(
        'reaches every field and button of a form longer than $width by $height cells, each drawn whole with its label once it has the keyboard',
        Effect.fnUntraced(function* ({ depth, ...size }) {
            const { rows, press, type } = yield* TestApp.rendered(LongForm, { submit: 'Create', initial: { region: 'r7' }, description: 'Everything a project needs before its first build' }, { ...size, theme: { depth } });
            const visits = yield* Effect.forEach(FIELDS, (label, index) =>
                Effect.gen(function* () {
                    yield* Effect.when(type(`v${index}`), Effect.succeed(index > 0));
                    const currentRows = yield* rows;
                    yield* press('tab');
                    return { label: currentRows.some((row) => row.includes(label)), value: index === 0 ? currentRows.some((row) => row.includes('✓  Region 7')) : currentRows.some((row) => row.includes(`v${index}`)), submit: currentRows.some((row) => row.includes('Create')) };
                }),
            );
            assert.deepStrictEqual(
                visits,
                FIELDS.map(() => ({ label: true, value: true, submit: true })),
            );
        }),
    );

    it.live(
        'draws a secret as marks, in color and without, and gives none of it to a selection',
        Effect.fnUntraced(function* () {
            const { type, press, frame, find, act, setup, copied, emitted } = yield* TestApp.rendered(EditorForm, { ...SUBMIT, initial: { quantity: '1' } }, { theme: {} });
            yield* press('tab');
            yield* type('hunter2');
            const currentFrame = yield* frame;
            assert.include(currentFrame, '•••••••');
            assert.notInclude(currentFrame, 'hunter2');
            const [mask] = yield* find('•••••••');
            assertTrue(mask !== undefined);
            yield* act(() => setup.mockMouse.drag(mask.x, mask.y, mask.x + 6, mask.y));
            yield* press('ctrl+c');
            assert.isUndefined(copied());
            assert.deepStrictEqual(emitted(), []);
        }),
    );

    it.live(
        'chooses among the literals of a schema by key and by click, refuses to submit without a choice, and takes an optional one back',
        Effect.fnUntraced(function* () {
            const { press, click, frame, emitted } = yield* TestApp.rendered(ReleaseForm, { submit: 'Publish' });
            yield* click('Publish');
            assert.include(yield* frame, 'Channel is required');
            yield* press('down return');
            yield* click('Publish');
            yield* click('Stable');
            yield* click('Slow');
            yield* click('Publish');
            yield* click('Slow');
            yield* click('Publish');
            assert.deepStrictEqual(
                emitted().map((event) => (event._tag === 'Submitted' ? [event.values.channel, Option.getOrNull(event.values.pace)] : event)),
                [
                    ['beta', null],
                    ['stable', 'slow'],
                    ['stable', null],
                ],
            );
        }),
    );

    it.live(
        'keeps Return for a new line in a field of several lines',
        Effect.fnUntraced(function* () {
            const { press, type, find } = yield* TestApp.rendered(ReleaseForm, { submit: 'Publish', initial: { channel: 'beta' } });
            yield* press('tab tab');
            yield* type('Faster');
            yield* press('return');
            yield* type('Smaller');
            const [[faster], [smaller]] = [yield* find('Faster'), yield* find('Smaller')];
            assertTrue(faster !== undefined && smaller !== undefined);
            assert.deepStrictEqual(smaller, { x: faster.x, y: faster.y + 1 });
        }),
    );
});
