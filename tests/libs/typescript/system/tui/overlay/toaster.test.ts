import { OpenTui } from '@effect/ui-opentui';
import { TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { createTestKeymap } from '@opentui/keymap/testing';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { Overlay } from '@rasm/tui/overlay';
import { Toaster } from '@rasm/tui/overlay/toaster';
import { Context, Duration, Effect, Function, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { TestClock } from 'effect/testing';
import { Command, Component, UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;
const Stage = { width: 40, height: 20 };
const Placement = Overlay.Placement.cases;

// --- [MODELS] --------------------------------------------------------------------------

const ToastMessage = UiSchema.TaggedEnum({ Push: { toast: Toaster.Toast }, Dismiss: { id: Toaster.Toast.fields.id } });

// --- [SERVICES] ------------------------------------------------------------------------

class ChangeToast extends Command.Service<ChangeToast>()('test/tui/ChangeToast', { args: { action: ToastMessage } }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const setup = Effect.fnUntraced(function* () {
    const { keymap } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true })),
        (opened) => Effect.sync(() => opened.cleanup()),
    );
    const context = yield* Layer.build(
        Overlay.make({ size: Stage, focused: Function.constNull }).pipe(Layer.effect(Overlay), Layer.provideMerge(Layer.effect(KeyMap, KeyMap.make({ keymap, typing: { get: Function.constFalse, subscribe: () => Function.constVoid } }))), Layer.provideMerge([AtomRegistry.layer, TestOpenTuiEvents.layer])),
    );
    return { overlay: Context.get(context, Overlay), registry: Context.get(context, AtomRegistry.AtomRegistry) };
});

const visibleIds = (registry: AtomRegistry.AtomRegistry) => registry.get(Overlay.stack).map(({ id }) => id);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToastCase = Component.provide(
    OpenTui.component({ name: 'ToastCase', model: Schema.Null, message: ToastMessage }).make({ init: () => null, update: ($, action) => $.run(ChangeToast.make({ action })), view: (h) => h.box.children(Toaster(h, { props: { limit: 2, ground: 'panel' } })) }),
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

describe('@rasm/tui Toaster', () => {
    it.effect(
        'opens a single notification surface for a nonempty toast queue and closes it after the last dismissal',
        Effect.fnUntraced(function* () {
            const { overlay, registry } = yield* setup();
            yield* Layer.build(Toaster.layer({ limit: 2, placement: Placement.Edge.make({ side: 'bottom', align: 'end' }) }).pipe(Layer.provide(Layer.mergeAll(Layer.succeed(Overlay, overlay), Layer.succeed(AtomRegistry.AtomRegistry, registry)))));
            const push = (id: string) => Toaster.push(Toaster.Toast.make({ id, tone: 'accent', text: id })).pipe(Effect.provideService(AtomRegistry.AtomRegistry, registry));
            const dismiss = (id: string) => Toaster.dismiss(id).pipe(Effect.provideService(AtomRegistry.AtomRegistry, registry));
            const settle = TestClock.adjust('1 millis');
            yield* settle;
            yield* push('Loaded');
            yield* settle;
            const opened = registry.get(Overlay.stack);
            assert.deepStrictEqual(
                opened.map(({ kind }) => kind._tag),
                ['Notification'],
            );
            yield* push('Saved');
            yield* settle;
            assert.deepStrictEqual(
                visibleIds(registry),
                opened.map(({ id }) => id),
            );
            yield* dismiss('Loaded');
            yield* settle;
            assert.deepStrictEqual(
                visibleIds(registry),
                opened.map(({ id }) => id),
            );
            yield* dismiss('Saved');
            yield* settle;
            assert.deepStrictEqual(visibleIds(registry), []);
        }),
    );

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
