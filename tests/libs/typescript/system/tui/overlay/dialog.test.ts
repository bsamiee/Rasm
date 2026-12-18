import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { Dialog } from '@rasm/tui/overlay/dialog';
import { Effect, Option, Schema } from 'effect';
import { Component, type Validation } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;
const ITEMS = [
    { id: 'blocked', label: 'Locked project', disabled: true },
    { id: 'plan', label: 'Graph plan' },
] as const;
const MIN_THREE: Validation.Rule<string> = [(value) => value.length >= 3, 'At least 3 characters'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const ConfirmCase = Component.provide(
    OpenTui.component({ name: 'ConfirmCase', props: Schema.Struct({ destructive: Schema.Boolean }), model: Schema.Null, message: Dialog.Confirm.success, events: Dialog.Confirm.success }).make({
        init: ($) => $.set(null).run(Dialog.Confirm.make({ body: 'Remove the archive?', accept: 'Remove', reject: 'Keep', destructive: $.props.destructive })),
        update: ($, answer) => $.emit(answer),
        view: (h) => h.text('Archive manager'),
    }),
    Dialog.layer,
);

const PromptCase = Component.provide(
    OpenTui.component({ name: 'PromptCase', props: Schema.Struct({ required: Schema.optionalKey(Schema.String), initial: Schema.optionalKey(Schema.String), enforceMin: Schema.optionalKey(Schema.Boolean) }), model: Schema.Null, message: Dialog.Prompt.success, events: Dialog.Prompt.success }).make({
        init: ($) => $.set(null).run(Dialog.Prompt.make({ label: 'Workspace name', submit: 'Create workspace', ...($.props.required !== undefined && { required: $.props.required }), ...($.props.initial !== undefined && { initial: $.props.initial }), ...($.props.enforceMin === true && { rules: [MIN_THREE] }) })),
        update: ($, answer) => $.emit(answer),
        view: (h) => h.text('Workspace manager'),
    }),
    Dialog.layer,
);

const ChooseCase = Component.provide(
    OpenTui.component({ name: 'ChooseCase', props: Schema.Struct({ filtered: Schema.Boolean }), model: Schema.Null, message: Dialog.Choose.success, events: Dialog.Choose.success }).make({
        init: ($) => $.set(null).run(Dialog.Choose.make({ title: 'Open project', items: ITEMS, empty: 'No matching project', ...($.props.filtered && { filter: { placeholder: 'Find project' } }) })),
        update: ($, answer) => $.emit(answer),
        view: (h) => h.text('Projects'),
    }),
    Dialog.layer,
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Dialog', () => {
    it.effect.each([
        { destructive: false, keys: ['return'], accepted: true },
        { destructive: true, keys: ['return'], accepted: false },
        { destructive: true, keys: ['right', 'return'], accepted: true },
        { destructive: false, keys: ['left', 'return'], accepted: false },
        { destructive: false, keys: ['tab', 'return'], accepted: false },
        { destructive: false, keys: ['escape'], accepted: false },
    ])(
        'answers $accepted to $keys where destructive is $destructive',
        Effect.fnUntraced(function* ({ destructive, keys, accepted }) {
            const { root, overlay, press } = yield* TuiHarness.play(ConfirmCase, { destructive }, STAGE);
            yield* overlay.expect(Locator.text('Remove the archive?')).toExist();
            yield* Effect.forEach(keys, press, { discard: true });
            yield* overlay.expect(Locator.text('Remove the archive?')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [accepted]);
        }),
    );

    it.effect(
        'answers with the button it is clicked on',
        Effect.fnUntraced(function* () {
            const { root, overlay } = yield* TuiHarness.play(ConfirmCase, { destructive: true }, STAGE);
            yield* overlay.click(Locator.text('Remove', { exact: true }));
            yield* overlay.expect(Locator.text('Remove the archive?')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [true]);
        }),
    );

    it.effect(
        'holds a required prompt open until it has a value',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PromptCase, { required: 'Name is required' }, STAGE);
            yield* overlay.expect(Locator.tag('input')).toHaveValue('');
            yield* press('return');
            yield* overlay.expect(Locator.text('Name is required')).toExist();
            assert.deepStrictEqual(root.root.emitted, []);
            yield* overlay.type('Atlas');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.some('Atlas')]);
        }),
    );

    it.effect(
        'answers a prompt with the value it starts from',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PromptCase, { initial: 'draft' }, STAGE);
            yield* overlay.expect(Locator.tag('input')).toHaveValue('draft');
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [Option.some('draft')]);
        }),
    );

    it.effect(
        'holds a prompt open until its rules pass',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PromptCase, { enforceMin: true }, STAGE);
            yield* overlay.type('ab');
            yield* press('return');
            yield* overlay.expect(Locator.text('At least 3 characters')).toExist();
            assert.deepStrictEqual(root.root.emitted, []);
            yield* overlay.type('c');
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [Option.some('abc')]);
        }),
    );

    it.effect.each([
        { name: 'prompt left empty', props: {}, key: 'return' },
        { name: 'required prompt cancelled on Escape', props: { required: 'Required' }, key: 'escape' },
    ])(
        'answers a $name with nothing',
        Effect.fnUntraced(function* ({ props, key }) {
            const { root, overlay, press } = yield* TuiHarness.play(PromptCase, props, STAGE);
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press(key);
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.none()]);
        }),
    );

    it.effect(
        'refuses a disabled item and answers with the one its filter leaves',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ChooseCase, { filtered: true }, STAGE);
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* overlay.type('Graph');
            yield* overlay.expect(Locator.tag('input')).toHaveValue('Graph');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.some(ITEMS[1])]);
        }),
    );

    it.effect(
        'stays open on its empty message when no item matches',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ChooseCase, { filtered: true }, STAGE);
            yield* overlay.type('zz');
            yield* overlay.expect(Locator.text('No matching project')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'answers with the item the arrow keys reach, without a filter',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ChooseCase, { filtered: false }, STAGE);
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            yield* press('down');
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [Option.some(ITEMS[1])]);
        }),
    );

    it.effect(
        'answers a choice cancelled on Escape with nothing',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ChooseCase, { filtered: true }, STAGE);
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.none()]);
        }),
    );
});
