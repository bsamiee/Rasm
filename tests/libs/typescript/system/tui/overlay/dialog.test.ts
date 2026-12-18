import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { Dialog } from '@rasm/tui/overlay/dialog';
import { Effect, Option, Schema } from 'effect';
import { Component } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;
const items = [
    { id: 'blocked', label: 'Locked project', disabled: true },
    { id: 'plan', label: 'Graph plan' },
] as const;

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
    OpenTui.component({ name: 'PromptCase', props: Schema.Struct({ required: Schema.optionalKey(Schema.String) }), model: Schema.Null, message: Dialog.Prompt.success, events: Dialog.Prompt.success }).make({
        init: ($) => $.set(null).run(Dialog.Prompt.make({ label: 'Workspace name', submit: 'Create workspace', ...$.props })),
        update: ($, answer) => $.emit(answer),
        view: (h) => h.text('Workspace manager'),
    }),
    Dialog.layer,
);

const ChooseCase = Component.provide(
    OpenTui.component({ name: 'ChooseCase', model: Schema.Null, message: Dialog.Choose.success, events: Dialog.Choose.success }).make({
        init: ($) => $.set(null).run(Dialog.Choose.make({ title: 'Open project', items, filter: { placeholder: 'Find project' } })),
        update: ($, answer) => $.emit(answer),
        view: (h) => h.text('Projects'),
    }),
    Dialog.layer,
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui Dialog', () => {
    it.effect.each([
        { destructive: false, keys: ['return'], accepted: true },
        { destructive: true, keys: ['return'], accepted: false },
        { destructive: true, keys: ['right', 'return'], accepted: true },
        { destructive: false, keys: ['escape'], accepted: false },
    ])(
        'resolves confirm ($destructive, $keys) to $accepted',
        Effect.fnUntraced(function* ({ destructive, keys, accepted }) {
            const { root, overlay, press } = yield* TuiHarness.play(ConfirmCase, { destructive }, stage);
            yield* overlay.expect(Locator.text('Remove the archive?')).toExist();
            yield* Effect.forEach(keys, press, { discard: true });
            yield* overlay.expect(Locator.text('Remove the archive?')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [accepted]);
        }),
    );

    it.effect(
        'clicking an action that is not focused resolves it',
        Effect.fnUntraced(function* () {
            const { root, overlay } = yield* TuiHarness.play(ConfirmCase, { destructive: true }, stage);
            yield* overlay.click(Locator.text('Remove', { exact: true }));
            yield* overlay.expect(Locator.text('Remove the archive?')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [true]);
        }),
    );

    it.effect(
        'requires a value before resolving a prompt and returns the submitted text',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PromptCase, { required: 'Name is required' }, stage);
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

    it.effect.each([
        { partition: 'empty optional prompt', props: {}, key: 'return' },
        { partition: 'cancelled required prompt', props: { required: 'Required' }, key: 'escape' },
    ])(
        'returns no value for a $partition',
        Effect.fnUntraced(function* ({ props, key }) {
            const { root, overlay, press } = yield* TuiHarness.play(PromptCase, props, stage);
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press(key);
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.none()]);
        }),
    );

    it.effect(
        'refuses a disabled choice and returns the matching enabled item',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ChooseCase, {}, stage);
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* overlay.type('Graph');
            yield* overlay.expect(Locator.tag('input')).toHaveValue('Graph');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.some(items[1])]);
        }),
    );

    it.effect(
        'dismisses a choice without returning an item',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ChooseCase, {}, stage);
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [Option.none()]);
        }),
    );
});
