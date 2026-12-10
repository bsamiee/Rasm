import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { CommandPalette } from '@rasm/tui/overlay/command-palette';
import { Dialog } from '@rasm/tui/overlay/dialog';
import { Toaster } from '@rasm/tui/overlay/toaster';
import { Duration, Effect, Option, Schema } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import { TestClock } from 'effect/testing';
import { Command, Component, UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;
const items = [
    { id: 'blocked', label: 'Locked project', disabled: true },
    { id: 'plan', label: 'Graph plan' },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const PaletteEvent = UiSchema.TaggedEnum({ Invoked: { id: Schema.String } });
const PaletteMessage = Schema.Union([PaletteEvent, CommandPalette.Event]);
const ToastMessage = UiSchema.TaggedEnum({ Push: { toast: Toaster.Toast }, Dismiss: { id: Toaster.Toast.fields.id } });

// --- [SERVICES] ------------------------------------------------------------------------

class ChangeToast extends Command.Service<ChangeToast>()('test/tui/ChangeToast', { args: { action: ToastMessage } }) {}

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

const PaletteCase = OpenTui.component({ name: 'PaletteCase', model: Schema.Null, message: PaletteMessage, events: PaletteMessage }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: () => [
        KeyMap.subscribe([
            { id: 'archive', desc: 'Archive', category: 'Project', enabled: false, message: PaletteEvent.Invoked({ id: 'archive' }) },
            { id: 'publish', desc: 'Publish', category: 'Project', message: PaletteEvent.Invoked({ id: 'publish' }) },
        ]),
    ],
    view: (h) => h.box.children(CommandPalette(h, { props: { trigger: 'ctrl+p', title: 'Commands', placeholder: 'Find command' }, onEmit: (event) => event })),
});

const ToastCase = Component.provide(
    OpenTui.component({ name: 'ToastCase', model: Schema.Null, message: ToastMessage }).make({
        init: () => null,
        update: ($, action) => $.run(ChangeToast.make({ action })),
        view: (h) => h.box.children(Toaster(h, { props: { limit: 2, ground: 'panel' } })),
    }),
    ChangeToast.toLayer(
        Effect.map(
            Effect.context<AtomRegistry.AtomRegistry>(),
            (context) =>
                ({ action }) =>
                    ToastMessage.match(action, { Push: ({ toast }) => Toaster.push(toast), Dismiss: ({ id }) => Toaster.dismiss(id) }).pipe(Effect.provideContext(context)),
        ),
    ),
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

    it.effect.each([
        { label: 'Keep', accepted: false },
        { label: 'Remove', accepted: true },
    ])(
        'clicking $label resolves the corresponding action even when it is not the focused action',
        Effect.fnUntraced(function* ({ label, accepted }) {
            const { root, overlay } = yield* TuiHarness.play(ConfirmCase, { destructive: true }, stage);
            yield* overlay.click(Locator.text(label, { exact: true }));
            yield* overlay.expect(Locator.text('Remove the archive?')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [accepted]);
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

describe('@rasm/tui CommandPalette', () => {
    it.effect(
        'executes an enabled command by its searched title and reports the chosen identity',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, {}, stage);
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* overlay.type('Publish');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [PaletteEvent.Invoked({ id: 'publish' }), CommandPalette.Event.Executed({ id: 'publish' })]);
        }),
    );

    it.effect(
        'keeps disabled results from running and reports dismissal',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, {}, stage);
            yield* press('ctrl+p');
            yield* overlay.type('Archive');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toHaveValue('Archive');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [CommandPalette.Event.Dismissed()]);
        }),
    );
});

describe('@rasm/tui Toaster', () => {
    it.effect(
        'limits visible notifications to the newest two, replaces an existing id and reveals a queued toast on dismissal',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(ToastCase, {}, stage);
            yield* Effect.forEach(
                [
                    { id: 'one', tone: 'accent', text: 'Index opened' },
                    { id: 'two', tone: 'warning', text: 'Partial import' },
                    { id: 'three', tone: 'success', text: 'Export complete' },
                ] as const,
                (toast) => Effect.sync(() => root.root.send(ToastMessage.Push({ toast }))),
                { discard: true },
            );
            yield* root.expect(Locator.text('Index opened')).toBeAbsent();
            yield* root.expect(Locator.text('Partial import')).toExist();
            yield* root.expect(Locator.text('Export complete')).toExist();
            root.root.send(ToastMessage.Push({ toast: { id: 'two', tone: 'warning', text: 'Import retried' } }));
            yield* root.expect(Locator.text('Partial import')).toBeAbsent();
            yield* root.expect(Locator.text('Import retried')).toHaveCount(1);
            yield* root.click('Export complete');
            yield* root.expect(Locator.text('Export complete')).toBeAbsent();
            yield* root.expect(Locator.text('Index opened')).toExist();
        }),
    );

    it.effect(
        'expires exactly at its duration without expiring persistent notifications',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(ToastCase, {}, stage);
            root.root.send(ToastMessage.Push({ toast: { id: 'persistent', tone: 'warning', text: 'Needs attention' } }));
            root.root.send(ToastMessage.Push({ toast: { id: 'timed', tone: 'success', text: 'Completed', duration: Duration.seconds(2) } }));
            yield* root.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1999));
            yield* root.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1));
            yield* root.expect(Locator.text('Completed')).toBeAbsent();
            yield* root.expect(Locator.text('Needs attention')).toExist();
            root.root.send(ToastMessage.Dismiss({ id: 'persistent' }));
            yield* root.expect(Locator.text('Needs attention')).toBeAbsent();
        }),
    );
});
