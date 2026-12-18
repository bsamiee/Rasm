import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it, layer } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { Overlay } from '@rasm/tui/overlay';
import { Toaster } from '@rasm/tui/overlay/toaster';
import { Duration, Effect, Layer, Queue, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { TestClock } from 'effect/testing';
import { Command, Component, UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';
import { overlayLayer } from '#/overlay-layer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ToastMessage = UiSchema.TaggedEnum({ Push: { toast: Toaster.Toast }, ClaimedEscape: {} });

// --- [SERVICES] ------------------------------------------------------------------------

class ChangeToast extends Command.Service<ChangeToast>()('test/tui/ChangeToast', { args: { action: ToastMessage } }) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToastCase = Component.provide(
    OpenTui.component({ name: 'ToastCase', props: Schema.Struct({ interceptEscape: Schema.optionalKey(Schema.Boolean) }), model: Schema.Int, message: ToastMessage }).make({
        init: () => 0,
        update: ($, action) => (action._tag === 'ClaimedEscape' ? $.model + 1 : $.run(ChangeToast.make({ action }))),
        subscriptions: ({ props }) => [props.interceptEscape === true && KeyMap.subscribe([{ on: 'dismiss', message: ToastMessage.ClaimedEscape() }])],
        view: (h, claimed) => h.box.children(h.text(`claimed:${claimed}`), Toaster(h, { props: { limit: 2, ground: 'panel' } })),
    }),
    ChangeToast.toLayer(
        Effect.map(
            Effect.context<AtomRegistry.AtomRegistry>(),
            (context) =>
                ({ action }) =>
                    ToastMessage.match(action, { Push: ({ toast }) => Toaster.push(toast), ClaimedEscape: () => Effect.void }).pipe(Effect.provideContext(context)),
        ),
    ),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Toaster', () => {
    layer(overlayLayer, { buildPerTest: true })('layer', (suite) => {
        suite.effect(
            'holds one overlay open from the first toast to the last dismissal',
            Effect.fnUntraced(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const stacks = yield* Queue.unbounded<readonly string[]>();
                yield* Effect.acquireRelease(
                    Effect.sync(() =>
                        registry.subscribe(Overlay.stack, (entries) => {
                            Queue.offerUnsafe(
                                stacks,
                                entries.map(({ kind }) => kind._tag),
                            );
                        }),
                    ),
                    (detach) => Effect.sync(detach),
                );
                yield* Layer.build(Toaster.layer({ limit: 2, placement: Overlay.Placement.cases.Edge.make({ side: 'bottom', align: 'end' }) }));
                yield* Toaster.push(Toaster.Toast.make({ id: 'loaded', tone: 'accent', text: 'Loaded' }));
                const opened = yield* Queue.take(stacks);
                yield* Toaster.push(Toaster.Toast.make({ id: 'saved', tone: 'accent', text: 'Saved' }));
                yield* Toaster.dismiss('loaded');
                yield* Toaster.dismiss('saved');
                const closed = yield* Queue.take(stacks);
                assert.deepStrictEqual([opened, closed, ...(yield* Queue.clear(stacks))], [['Notification'], []]);
            }),
        );
    });

    it.effect(
        'shows the newest toasts up to its limit, updates one in place, and reveals the next on a click',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(ToastCase, {}, STAGE);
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
        'dismisses the newest toast on Escape',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(ToastCase, {}, STAGE);
            root.root.send(ToastMessage.Push({ toast: { id: 'first', tone: 'accent', text: 'First notice' } }));
            root.root.send(ToastMessage.Push({ toast: { id: 'second', tone: 'warning', text: 'Second notice' } }));
            yield* root.expect(Locator.text('Second notice')).toExist();
            yield* press('escape');
            yield* root.expect(Locator.text('Second notice')).toBeAbsent();
            yield* root.expect(Locator.text('First notice')).toExist();
        }),
    );

    it.effect(
        'leaves Escape to content that claims it',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(ToastCase, { interceptEscape: true }, STAGE);
            root.root.send(ToastMessage.Push({ toast: { id: 'kept', tone: 'accent', text: 'Kept notice' } }));
            yield* root.expect(Locator.text('Kept notice')).toExist();
            yield* press('escape');
            yield* root.expect(Locator.text('claimed:1')).toExist();
            yield* root.expect(Locator.text('Kept notice')).toExist();
        }),
    );

    it.effect(
        'removes a toast once its duration passes since its last update, and keeps one without a duration',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(ToastCase, {}, STAGE);
            root.root.send(ToastMessage.Push({ toast: { id: 'persistent', tone: 'warning', text: 'Needs attention' } }));
            root.root.send(ToastMessage.Push({ toast: { id: 'timed', tone: 'success', text: 'Saving', duration: Duration.seconds(2) } }));
            yield* root.expect(Locator.text('Saving')).toExist();
            yield* TestClock.adjust(Duration.millis(1500));
            root.root.send(ToastMessage.Push({ toast: { id: 'timed', tone: 'success', text: 'Completed', duration: Duration.seconds(2) } }));
            yield* root.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1999));
            yield* root.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1));
            yield* root.expect(Locator.text('Completed')).toBeAbsent();
            yield* root.expect(Locator.text('Needs attention')).toExist();
        }),
    );
});
