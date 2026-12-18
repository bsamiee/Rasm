import { OpenTui } from '@effect/ui-opentui';
import { TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { assert, describe, it, layer } from '@effect/vitest';
import { assertSome, assertTrue } from '@effect/vitest/utils';
import { createTestRenderer } from '@opentui/core/testing';
import { Terminal } from '@rasm/color/theme/terminal';
import { TuiHost } from '@rasm/tui/host';
import { KeyMap } from '@rasm/tui/keymap';
import { Overlay } from '@rasm/tui/overlay';
import { Theme } from '@rasm/tui/theme';
import { Array, Context, Deferred, Effect, Fiber, Layer, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Renderer } from 'effect/ui';
import { overlayLayer } from '#/overlay-layer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 40, height: 20 };
const Placement = Overlay.Placement.cases;
const Kind = Overlay.Kind.cases;

// --- [MODELS] --------------------------------------------------------------------------

const Panel = OpenTui.component({ name: 'SamplePanel', props: Schema.Struct({ title: Schema.String }), message: Schema.String, events: Schema.String, model: Schema.Null }).make({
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

const spec = (title: string) => ({ result: Schema.String, content: Panel, props: () => ({ title }), settle: (answer: string) => Option.some(answer) });

const visibleIds = (registry: AtomRegistry.AtomRegistry) => registry.get(Overlay.stack).map(({ id }) => id);

const opening = Effect.fnUntraced(function* <A, E, R>(open: Effect.Effect<A, E, R>) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const held = visibleIds(registry);
    const answer = yield* Effect.forkChild(open, { startImmediately: true });
    return { answer, id: Option.getOrThrow(Array.head(Array.difference(visibleIds(registry), held))) };
});

const editor = { result: Schema.String, content: Input, props: () => ({}), settle: () => Option.none(), close: () => Effect.succeedSome('closed') };

const native = Effect.fnUntraced(function* (depth?: (typeof Terminal.Encoded)['depth']) {
    const session = yield* Effect.acquireRelease(
        Effect.promise(() => createTestRenderer(STAGE)),
        (opened) => Effect.promise(() => opened.dispose()),
    );
    const terminal = depth === undefined ? Option.none() : Option.some(yield* Schema.decodeEffect(Terminal)({ depth }));
    const context = yield* Layer.build(TuiHost.layer(session.renderer, Effect.fromResult(Theme.of({ terminal }))));
    return { ...session, context, overlay: Context.get(context, Overlay), registry: Context.get(context, AtomRegistry.AtomRegistry), settle: Effect.promise(() => session.flush()) };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(Overlay, () => {
    layer(overlayLayer, { buildPerTest: true })('stack and lifecycle', (suite) => {
        suite.effect(
            'draws notifications above later overlays and gives keys to the top modal and to notifications alone',
            Effect.fnUntraced(function* () {
                const overlay = yield* Overlay;
                const registry = yield* AtomRegistry.AtomRegistry;
                const keys = yield* KeyMap;
                const notice = yield* opening(overlay.open({ ...spec('Notice'), kind: Kind.Notification.make({}) }));
                const popover = yield* opening(overlay.open({ ...spec('Popover'), kind: Kind.Popover.make({}) }));
                const lower = yield* opening(overlay.open(spec('Lower modal')));
                const upper = yield* opening(overlay.open(spec('Upper modal')));
                assert.deepStrictEqual(visibleIds(registry), [popover.id, lower.id, upper.id, notice.id]);
                const live = () => [Option.none(), ...[popover, lower, upper, notice].map(({ id }) => Option.some(id))].map(keys.live);
                assert.deepStrictEqual(live(), [false, false, false, true, true]);
                yield* Fiber.interrupt(upper.answer);
                assert.deepStrictEqual(live(), [false, false, true, false, true]);
                yield* Fiber.interrupt(lower.answer);
                assert.deepStrictEqual(live(), [true, true, false, false, true]);
            }),
        );

        suite.effect(
            'answers the overlay it settles and leaves the others open',
            Effect.fnUntraced(function* () {
                const overlay = yield* Overlay;
                const registry = yield* AtomRegistry.AtomRegistry;
                const lower = yield* opening(overlay.open(spec('Lower modal')));
                const upper = yield* opening(overlay.open(spec('Upper modal')));
                yield* overlay.settle(lower.id, 'lower accepted');
                assert.strictEqual(yield* Fiber.join(lower.answer), 'lower accepted');
                yield* overlay.settle(lower.id, 'ignored');
                assert.deepStrictEqual(visibleIds(registry), [upper.id]);
            }),
        );

        suite.effect.each([
            { name: 'has no way to close', close: undefined },
            { name: 'vetoes it', close: () => Effect.succeedNone },
        ])(
            'stays open when asked to close and it $name',
            Effect.fnUntraced(function* ({ close }) {
                const overlay = yield* Overlay;
                const { id } = yield* opening(overlay.open({ ...spec('Required'), ...(close !== undefined && { close }) }));
                assert.isFalse(yield* overlay.close(id));
                assert.deepStrictEqual(visibleIds(yield* AtomRegistry.AtomRegistry), [id]);
            }),
        );

        suite.effect(
            'answers with what its close handler returns, once',
            Effect.fnUntraced(function* () {
                const overlay = yield* Overlay;
                const { answer, id } = yield* opening(overlay.open({ ...spec('Optional'), close: () => Effect.succeedSome('cancelled') }));
                assert.isTrue(yield* overlay.close(id));
                assert.strictEqual(yield* Fiber.join(answer), 'cancelled');
                assert.isFalse(yield* overlay.close(id));
            }),
        );

        suite.effect(
            'follows the size of the terminal',
            Effect.fnUntraced(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const events = yield* TestOpenTuiEvents.TestOpenTuiEvents;
                assertSome(registry.get(Overlay.viewport), STAGE);
                events.resize(120, 40);
                assertSome(registry.get(Overlay.viewport), { width: 120, height: 40 });
            }),
        );
    });

    it.live.each([
        { name: 'in the center', placement: Placement.Center.make({}), expected: { left: 14, top: 8 } },
        { name: 'at the end of the top edge', placement: Placement.Edge.make({ side: 'top', align: 'end' }), expected: { left: 27, top: 0 } },
        { name: 'at the center of the bottom edge', placement: Placement.Edge.make({ side: 'bottom', align: 'center' }), expected: { left: 14, top: 16 } },
        { name: 'at the end of the left edge', placement: Placement.Edge.make({ side: 'left', align: 'end' }), expected: { left: 1, top: 16 } },
        { name: 'at the start of the right edge', placement: Placement.Edge.make({ side: 'right', align: 'start' }), expected: { left: 27, top: 0 } },
        { name: 'below an anchor with room', placement: Placement.Anchored.make({ anchor: { x: 6, y: 3, width: 5, height: 2 }, align: 'start' }), expected: { left: 6, top: 5 } },
        { name: 'above an anchor with no room below, kept inside the right edge', placement: Placement.Anchored.make({ anchor: { x: 37, y: 17, width: 3, height: 2 }, align: 'start' }), expected: { left: 28, top: 13 } },
        { name: 'under an anchor aligned to its end, kept inside the left edge', placement: Placement.Anchored.make({ anchor: { x: 2, y: 5, width: 3, height: 1 }, align: 'end' }), expected: { left: 0, top: 6 } },
    ])(
        'places a popover $name and takes its click there',
        Effect.fnUntraced(function* ({ placement, expected }) {
            const { renderer, context, overlay, settle, captureCharFrame, mockMouse } = yield* native();
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            const { answer } = yield* opening(overlay.open({ ...spec('Panel body'), placement, kind: Kind.Popover.make({}) })).pipe(Effect.provideContext(context));
            yield* settle;
            assert.deepStrictEqual(
                captureCharFrame()
                    .split('\n')
                    .flatMap((row, top) => (row.includes('Panel body') ? [{ left: row.indexOf('Panel body'), top }] : [])),
                [expected],
            );
            yield* Effect.promise(() => mockMouse.click(expected.left + 1, expected.top));
            assert.strictEqual(yield* Fiber.join(answer), 'accepted');
            yield* settle;
            assert.notInclude(captureCharFrame(), 'Panel body');
        }),
    );

    it.live(
        'leaves the content beneath a notification clickable',
        Effect.fnUntraced(function* () {
            const { renderer, context, overlay, settle, mockMouse } = yield* native();
            const clicked = yield* Deferred.make<string>();
            yield* Renderer.mount(Panel, { title: 'Content' }, renderer.root, {
                onEmit: (answer) => {
                    Deferred.doneUnsafe(clicked, Effect.succeed(answer));
                },
            }).pipe(Effect.provideContext(context));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* opening(overlay.open({ ...spec('Notice'), placement: Placement.Edge.make({ side: 'bottom', align: 'end' }), kind: Kind.Notification.make({}) })).pipe(Effect.provideContext(context));
            yield* settle;
            yield* Effect.promise(() => mockMouse.click(1, 1));
            assert.strictEqual(yield* Deferred.await(clicked), 'accepted');
        }),
    );

    it.live(
        'closes the top overlay alone on a backdrop click, unless it vetoes',
        Effect.fnUntraced(function* () {
            const { renderer, context, overlay, registry, settle, mockMouse } = yield* native(24);
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            const vetoing = yield* opening(overlay.open({ ...spec('Locked'), close: () => Effect.succeedNone })).pipe(Effect.provideContext(context));
            const closing = yield* opening(overlay.open({ ...spec('Dismiss'), close: () => Effect.succeedSome('backdrop') })).pipe(Effect.provideContext(context));
            yield* settle;
            yield* Effect.promise(() => mockMouse.click(0, 0));
            assert.strictEqual(yield* Fiber.join(closing.answer), 'backdrop');
            yield* settle;
            yield* Effect.promise(() => mockMouse.click(0, 0));
            yield* settle;
            assert.deepStrictEqual(visibleIds(registry), [vetoing.id]);
        }),
    );

    it.live.each([
        { name: 'resizes its part', widths: [5, 2], left: 17 },
        { name: 'leaves', widths: [], left: 14 },
    ])(
        'centers a popover in what a sidebar leaves free, also after the sidebar $name',
        Effect.fnUntraced(function* ({ widths, left }) {
            const { renderer, context, overlay, settle, waitForFrame } = yield* native();
            const sidebar = yield* Renderer.mount(Sidebar, { widths: [5, 4] }, renderer.root).pipe(Effect.provideContext(context));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* opening(overlay.open({ ...spec('Panel body'), kind: Kind.Popover.make({}) })).pipe(Effect.provideContext(context));
            const drawnAt = (column: number) => Effect.promise(() => waitForFrame((frame) => frame.split('\n').some((row) => row.indexOf('Panel body') === column)));
            yield* drawnAt(18);
            sidebar.setProps({ widths });
            yield* settle;
            yield* Effect.yieldNow;
            yield* settle;
            yield* drawnAt(left);
        }),
    );

    it.live(
        'leaves focus with the opener of a popover',
        Effect.fnUntraced(function* () {
            const { renderer, context, overlay, settle } = yield* native();
            yield* Renderer.mount(Input, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* settle;
            const opener = renderer.currentFocusedRenderable;
            assert.isNotNull(opener);
            yield* opening(overlay.open({ ...spec('Popover'), kind: Kind.Popover.make({}) })).pipe(Effect.provideContext(context));
            yield* settle;
            assert.strictEqual(renderer.currentFocusedRenderable, opener);
        }),
    );

    it.live(
        'holds focus inside a modal and returns it to the opener on close',
        Effect.fnUntraced(function* () {
            const { renderer, context, overlay, settle } = yield* native();
            yield* Renderer.mount(Input, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* settle;
            const opener = renderer.currentFocusedRenderable;
            assertTrue(opener !== null);
            const { answer, id } = yield* opening(overlay.open(editor)).pipe(Effect.provideContext(context));
            yield* settle;
            const modal = renderer.currentFocusedRenderable;
            assertTrue(modal !== null && modal !== opener);
            opener.focus();
            yield* settle;
            assert.strictEqual(renderer.currentFocusedRenderable, modal);
            yield* overlay.close(id);
            yield* Fiber.join(answer);
            yield* settle;
            assert.strictEqual(renderer.currentFocusedRenderable, opener);
        }),
    );

    it.live(
        'closes a modal whose opener is gone',
        Effect.fnUntraced(function* () {
            const { renderer, context, overlay, settle } = yield* native();
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            const { answer, id } = yield* Effect.gen(function* () {
                yield* Renderer.mount(Input, {}, renderer.root).pipe(Effect.provideContext(context));
                yield* settle;
                const opened = yield* opening(overlay.open(editor)).pipe(Effect.provideContext(context));
                yield* settle;
                return opened;
            }).pipe(Effect.scoped);
            yield* settle;
            yield* overlay.close(id);
            assert.strictEqual(yield* Fiber.join(answer), 'closed');
        }),
    );
});
