import { OpenTui } from '@effect/ui-opentui';
import { TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { createTestRenderer } from '@opentui/core/testing';
import { createTestKeymap } from '@opentui/keymap/testing';
import { TuiError } from '@rasm/tui/errors';
import { TuiHost } from '@rasm/tui/host';
import { KeyMap } from '@rasm/tui/keymap';
import { Overlay } from '@rasm/tui/overlay';
import { Toaster } from '@rasm/tui/overlay/toaster';
import { Theme } from '@rasm/tui/theme';
import { Array, Context, Effect, ErrorReporter, Fiber, Function, Layer, Option, Schema } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { TestClock } from 'effect/testing';
import { Renderer } from 'effect/ui';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Stage = { width: 40, height: 20 };

const Placement = Overlay.Placement.cases;

const Kind = Overlay.Kind.cases;

// --- [MODELS] --------------------------------------------------------------------------

const Panel = OpenTui.component({
    name: 'SamplePanel',
    props: Schema.Struct({ title: Schema.String }),
    message: Schema.String,
    events: Schema.String,
    model: Schema.Null,
}).make({
    init: () => null,
    update: ($, answer) => $.emit(answer),
    subscriptions: () => [KeyMap.subscribe([{ on: 'accept', message: 'accepted' }])],
    view: (h) => h.box.style({ width: 12, height: 4 }).on('mousedown', 'accepted').children(h.text(h.props.title)),
});

const Input = OpenTui.component({ name: 'Editor', model: Schema.String, message: Schema.String }).make({
    init: () => '',
    update: (_, text) => text,
    view: (h, text) =>
        h.input
            .style({ width: 12 })
            .focused(true)
            .value(text)
            .on('input', ({ value }) => value),
});

const Sidebar = OpenTui.component({ name: 'Sidebar', props: Schema.Struct({ widths: Schema.Array(Schema.Int) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: (_, message) => message,
    view: (h) =>
        h.box.style({ flexDirection: 'row' }).children(
            h.props.widths.map((width, index) =>
                h.box
                    .key(String(index))
                    .style({ width, height: 20 })
                    .onMount(Overlay.reserve({ side: 'left' })),
            ),
        ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const spec = (title: string) => ({
    result: Schema.String,
    content: Panel,
    props: () => ({ title }),
    settle: (answer: string) => Option.some(answer),
});

const setup = Effect.fnUntraced(function* () {
    const { keymap } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true })),
        (opened) => Effect.sync(() => opened.cleanup()),
    );
    const context = yield* Layer.build(Overlay.layer({ size: Stage, focused: Function.constNull }).pipe(Layer.provideMerge(KeyMap.layer({ keymap, typing: { get: Function.constFalse, subscribe: () => Function.constVoid } })), Layer.provideMerge(Layer.mergeAll(AtomRegistry.layer, TestOpenTuiEvents.layer))));
    return {
        overlay: Context.get(context, Overlay),
        registry: Context.get(context, AtomRegistry.AtomRegistry),
        keys: Context.get(context, KeyMap),
        events: Context.get(context, TestOpenTuiEvents.TestOpenTuiEvents),
    };
});

const visibleIds = (registry: AtomRegistry.AtomRegistry) => registry.get(Overlay.stack).map(({ id }) => id);

const native = Effect.fnUntraced(function* () {
    const session = yield* Effect.acquireRelease(
        Effect.promise(() => createTestRenderer(Stage)),
        (opened) => Effect.promise(() => opened.dispose()),
    );
    const context = yield* Layer.build(TuiHost.layer(session.renderer, Effect.fromResult(Theme.of({ terminal: Option.none() }))));
    return {
        ...session,
        context,
        overlay: Context.get(context, Overlay),
        registry: Context.get(context, AtomRegistry.AtomRegistry),
        settle: Effect.promise(() => session.flush()),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'refuses a non-interactive terminal before opening a renderer, even when color is available',
    Effect.fnUntraced(function* () {
        const failure = yield* TuiHost.run(Input, {}).pipe(Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: false, canPrompt: false }), Effect.flip);
        assert.instanceOf(failure, TuiError);
        assert.deepStrictEqual(failure.reason, { _tag: 'NotInteractive' });
        assert.strictEqual(failure.subject, 'terminal');
        assert.strictEqual(failure[ErrorReporter.severity], 'Warn');
    }),
);

describe('@rasm/tui Overlay', () => {
    it.effect(
        'stacks popovers and modals beneath persistent notifications and releases the correct scope on settlement',
        Effect.fnUntraced(function* () {
            const { overlay, registry, keys } = yield* setup();
            const notice = yield* overlay.open({ ...spec('Notice'), kind: Kind.Notification.make({}) }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            const popover = yield* overlay.open({ ...spec('Popover'), kind: Kind.Popover.make({}) }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            const modal = yield* overlay.open(spec('Modal')).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            const upper = yield* overlay.open({ ...spec('Upper modal') }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            const layers = registry.get(Overlay.stack);
            assert.deepStrictEqual(
                layers.map(({ kind }) => kind._tag),
                ['Popover', 'Modal', 'Modal', 'Notification'],
            );
            const popId = Option.getOrThrow(Array.get(layers, 0)).id;
            const lowerId = Option.getOrThrow(Array.get(layers, 1)).id;
            const topId = Option.getOrThrow(Array.get(layers, 2)).id;
            const toastId = Option.getOrThrow(Array.get(layers, 3)).id;
            assert.deepStrictEqual([Option.none(), Option.some(popId), Option.some(lowerId), Option.some(topId), Option.some(toastId)].map(keys.live), [false, false, false, true, true]);
            yield* overlay.settle(topId, 'top accepted');
            assert.strictEqual(yield* Fiber.join(upper), 'top accepted');
            assert.deepStrictEqual(visibleIds(registry), [popId, lowerId, toastId]);
            assert.isTrue(keys.live(Option.some(lowerId)));
            yield* Fiber.interrupt(modal);
            assert.deepStrictEqual(visibleIds(registry), [popId, toastId]);
            assert.isTrue(keys.live(Option.none()));
            yield* overlay.settle(popId, 'popover accepted');
            assert.strictEqual(yield* Fiber.join(popover), 'popover accepted');
            yield* overlay.settle(toastId, 'notice accepted');
            assert.strictEqual(yield* Fiber.join(notice), 'notice accepted');
            assert.deepStrictEqual(visibleIds(registry), []);
        }),
    );

    it.effect(
        'refuses dismissal until the close policy answers and settles exactly the accepted value',
        Effect.fnUntraced(function* () {
            const { overlay, registry } = yield* setup();
            const vetoed = yield* overlay.open({ ...spec('Required'), close: () => Effect.succeedNone }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            const requiredId = Option.getOrThrow(Array.head(visibleIds(registry)));
            assert.isFalse(yield* overlay.close(requiredId));
            assert.deepStrictEqual(visibleIds(registry), [requiredId]);
            const dismissible = yield* overlay.open({ ...spec('Optional'), close: () => Effect.succeedSome('cancelled') }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            const optionalId = Option.getOrThrow(Array.last(visibleIds(registry)));
            assert.isTrue(yield* overlay.close(optionalId));
            assert.strictEqual(yield* Fiber.join(dismissible), 'cancelled');
            assert.deepStrictEqual(visibleIds(registry), [requiredId]);
            assert.isFalse(yield* overlay.close(optionalId));
            yield* Fiber.interrupt(vetoed);
            assert.deepStrictEqual(visibleIds(registry), []);
        }),
    );

    it.effect(
        'updates the exposed viewport after a terminal resize',
        Effect.fnUntraced(function* () {
            const { registry, events } = yield* setup();
            assert.deepStrictEqual(registry.get(Overlay.viewport), Option.some(Stage));
            events.resize(31, 9);
            assert.deepStrictEqual(registry.get(Overlay.viewport), Option.some({ width: 31, height: 9 }));
        }),
    );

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

    it.live.each([
        { label: 'center', placement: Placement.Center.make({}), expected: { left: 14, top: 8 } },
        { label: 'top aligned right', placement: Placement.Edge.make({ side: 'top', align: 'end' }), expected: { left: 27, top: 0 } },
        { label: 'left aligned bottom', placement: Placement.Edge.make({ side: 'left', align: 'end' }), expected: { left: 1, top: 16 } },
        { label: 'anchor with room below', placement: Placement.Anchored.make({ anchor: { x: 6, y: 3, width: 5, height: 2 }, align: 'start' }), expected: { left: 6, top: 5 } },
        { label: 'bottom-right anchor flips above and clamps horizontally', placement: Placement.Anchored.make({ anchor: { x: 37, y: 17, width: 3, height: 2 }, align: 'start' }), expected: { left: 28, top: 13 } },
        { label: 'left anchor clamps end alignment', placement: Placement.Anchored.make({ anchor: { x: 2, y: 5, width: 3, height: 1 }, align: 'end' }), expected: { left: 0, top: 6 } },
    ])(
        'measures and places a popover at $label, then settles its clicked response',
        Effect.fnUntraced(function* ({ placement, expected }) {
            const { renderer, context, overlay, settle, captureCharFrame, mockMouse } = yield* native();
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            const opened = yield* overlay.open({ ...spec('Panel body'), placement, kind: Kind.Popover.make({}) }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            yield* settle;
            const frame = captureCharFrame().split('\n');
            const top = frame.findIndex((row) => row.includes('Panel body'));
            assert.strictEqual(top, expected.top);
            assert.strictEqual(frame[top]?.indexOf('Panel body'), expected.left);
            yield* Effect.promise(() => mockMouse.click(expected.left + 1, expected.top));
            yield* settle;
            assert.strictEqual(yield* Fiber.join(opened), 'accepted');
            yield* settle;
            assert.notInclude(captureCharFrame(), 'Panel body');
        }),
    );

    it.live.each([
        { label: 'resizes a reservation', widths: [5, 2], left: 17 },
        { label: 'unmounts all reservations', widths: [], left: 14 },
    ])(
        'adds left reservations and recenters the popover when the sidebar $label',
        Effect.fnUntraced(function* ({ widths, left }) {
            const { renderer, context, overlay, settle, captureCharFrame, waitForFrame } = yield* native();
            const sidebar = yield* Renderer.mount(Sidebar, { widths: [5, 4] }, renderer.root).pipe(Effect.provideContext(context));
            const reservation = Option.getOrThrow(Array.head(renderer.root.getChildren()));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* settle;
            const opened = yield* overlay.open({ ...spec('Panel body'), kind: Kind.Popover.make({}) }).pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            yield* settle;
            assert.deepStrictEqual(
                reservation.getChildren().map(({ width }) => width),
                [5, 4],
            );
            assert.strictEqual(captureCharFrame().split('\n')[8]?.indexOf('Panel body'), 18);

            sidebar.setProps({ widths });
            yield* settle;
            yield* Effect.yieldNow;
            yield* settle;
            assert.deepStrictEqual(
                reservation.getChildren().map(({ width }) => width),
                widths,
            );
            const positioned = yield* Effect.promise(() => waitForFrame((frame) => frame.split('\n')[8]?.indexOf('Panel body') === left));
            assert.strictEqual(positioned.split('\n')[8]?.indexOf('Panel body'), left);
            yield* Fiber.interrupt(opened);
        }),
    );

    it.live(
        'blurs an opener, traps focus below the modal, and restores the opener after closure',
        Effect.fnUntraced(function* () {
            const { renderer, context, overlay, registry, settle } = yield* native();
            yield* Renderer.mount(Input, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* settle;
            const opener = Option.getOrThrow(Option.fromNullishOr(renderer.currentFocusedRenderable));
            const answer = yield* overlay
                .open({
                    result: Schema.String,
                    content: Input,
                    props: () => ({}),
                    settle: () => Option.none(),
                    close: () => Effect.succeedSome('closed'),
                })
                .pipe(Effect.forkChild);
            yield* Effect.yieldNow;
            yield* settle;
            const modal = Option.getOrThrow(Option.fromNullishOr(renderer.currentFocusedRenderable));
            assert.notStrictEqual(opener, modal);
            assert.isFalse(opener.focused);
            opener.focus();
            yield* settle;
            assert.strictEqual(renderer.currentFocusedRenderable, modal);
            const id = Option.getOrThrow(Array.head(visibleIds(registry)));
            assert.isTrue(yield* overlay.close(id));
            assert.strictEqual(yield* Fiber.join(answer), 'closed');
            yield* settle;
            assert.strictEqual(renderer.currentFocusedRenderable, opener);
        }),
    );
});
