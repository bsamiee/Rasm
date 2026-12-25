import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiOverlay } from '@rasm/tui/overlay';
import { mountTui } from '@rasm/tui/testing/mount-tui';
import { Effect, Fiber, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 40, height: 20, theme: { depth: 24 } } as const;
const { Aligned, Anchored } = TuiOverlay.Placement.cases;

const Panel = OpenTui.component({ name: 'Panel', props: Schema.Struct({ title: Schema.String }), message: Schema.String, events: Schema.String, model: Schema.Null }).make({
    init: () => null,
    update: ($, answer) => $.emit(answer),
    subscriptions: ({ props }) => [TuiKeymap.subscribe([{ on: 'accept', message: props.title }])],
    view: (h) => h.box.style({ width: 12, height: 4 }).on('mousedown', h.props.title).children(h.text(h.props.title)),
});

const Editor = OpenTui.component({ name: 'Editor', model: Schema.String, message: Schema.String }).make({
    init: () => '',
    update: (_, text) => text,
    view: (h, text) =>
        h.input
            .style({ width: 12 })
            .focused(true)
            .value(text)
            .on('input', ({ value }) => value),
});

const App = OpenTui.component({ name: 'App', props: Schema.Struct({ sidebars: Schema.Int.pipe(Schema.Array, Schema.optional), editing: Schema.optional(Schema.Boolean) }), model: Schema.Int, message: Schema.Literals(['clicked', 'pressed']) }).make({
    init: () => 0,
    update: ($) => $.model + 1,
    subscriptions: () => [TuiKeymap.subscribe([{ on: 'accept', message: 'pressed' }])],
    view: (h, count) =>
        h.box.style({ flexDirection: 'row' }).children(
            h.props.sidebars?.map((width, index) =>
                h.box
                    .key(String(index))
                    .style({ width, height: STAGE.height })
                    .onMount(TuiOverlay.reserve({ side: 'left' })),
            ),
            h.props.editing === true && Editor(h, {}),
            h.box.on('mousedown', 'clicked').children(h.text(`count:${count}`)),
        ),
});

const panel = (title: string) => ({ content: Panel, props: { title }, resolve: Option.some<string> });

const editor = { content: Editor, props: {}, resolve: Option.none<string>, close: Effect.succeedSome('closed') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const opening = <A, E, R>(open: Effect.Effect<A, E, R>) => Effect.forkChild(open, { startImmediately: true });

const origins = (frame: string, text: string) => frame.split('\n').flatMap((row, top) => (row.includes(text) ? [{ left: row.indexOf(text), top }] : []));

// --- [TESTS] ---------------------------------------------------------------------------

describe('Overlay', () => {
    it.live(
        'gives a key to the top overlay, keeps it from everything beneath a modal, and leaves it to the content beneath a popover',
        Effect.fnUntraced(function* () {
            const { provide, press, frame } = yield* mountTui(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const popover = yield* opening(open({ ...panel('Popover'), kind: 'popover' }));
            const locked = yield* opening(open({ ...editor, close: undefined }));
            const modal = yield* opening(open(panel('Modal')));
            yield* frame;
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(modal), 'Modal');
            yield* press('return');
            assert.include(yield* frame, 'Popover');
            yield* Fiber.interrupt(locked);
            yield* frame;
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(popover), 'Popover');
            assert.include(yield* frame, 'count:0');
            yield* opening(open({ ...editor, kind: 'popover' }));
            yield* frame;
            yield* press('return');
            assert.include(yield* frame, 'count:1');
        }),
    );

    it.live(
        'draws a notification above a modal opened after it, and leaves the content beneath it clickable',
        Effect.fnUntraced(function* () {
            const { provide, click, frame } = yield* mountTui(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const notice = yield* opening(open({ ...panel('Notice'), kind: 'toast' }));
            yield* click(1, 0);
            assert.include(yield* frame, 'count:1');
            const modal = yield* opening(open(panel('Modal')));
            const drawn = yield* frame;
            assert.include(drawn, 'Notice');
            assert.notInclude(drawn, 'Modal');
            const [origin] = origins(drawn, 'Notice');
            assertTrue(origin !== undefined);
            yield* click(origin.left, origin.top);
            assert.strictEqual(yield* Fiber.join(notice), 'Notice');
            assert.include(yield* frame, 'Modal');
            yield* Fiber.interrupt(modal);
        }),
    );

    it.live.each([
        { name: 'Escape', act: ({ press }: { readonly press: (key: string) => Effect.Effect<void>; readonly click: (x: number, y: number) => Effect.Effect<void> }) => press('escape') },
        { name: 'a click on the backdrop', act: ({ click }: { readonly press: (key: string) => Effect.Effect<void>; readonly click: (x: number, y: number) => Effect.Effect<void> }) => click(0, 0) },
    ])(
        'closes the top overlay alone on $name, and neither one that vetoes nor one with no way to close',
        Effect.fnUntraced(function* ({ act }) {
            const harness = yield* mountTui(App, {}, STAGE);
            const { open } = yield* harness.provide(TuiOverlay);
            const locked = yield* opening(open(panel('Locked')));
            yield* harness.frame;
            yield* act(harness);
            assert.include(yield* harness.frame, 'Locked');
            yield* Fiber.interrupt(locked);
            const vetoing = yield* opening(open({ ...panel('Vetoing'), close: Effect.succeedNone }));
            const closing = yield* opening(open({ ...panel('Closing'), close: Effect.succeedSome('closed') }));
            yield* harness.frame;
            yield* act(harness);
            assert.strictEqual(yield* Fiber.join(closing), 'closed');
            yield* harness.frame;
            yield* act(harness);
            assert.include(yield* harness.frame, 'Vetoing');
            yield* Fiber.interrupt(vetoing);
        }),
    );

    it.live.each([
        { name: 'in the center', placement: Aligned.make({}), expected: { left: 14, top: 8 } },
        { name: 'at the end of the top edge', placement: Aligned.make({ horizontal: 'end', vertical: 'start' }), expected: { left: 27, top: 0 } },
        { name: 'at the center of the bottom edge', placement: Aligned.make({ vertical: 'end' }), expected: { left: 14, top: 16 } },
        { name: 'at the end of the left edge', placement: Aligned.make({ horizontal: 'start', vertical: 'end' }), expected: { left: 1, top: 16 } },
        { name: 'at the start of the right edge', placement: Aligned.make({ horizontal: 'end', vertical: 'start' }), expected: { left: 27, top: 0 } },
        { name: 'below an anchor with room', placement: Anchored.make({ anchor: { x: 6, y: 3, width: 5, height: 2 }, align: 'start' }), expected: { left: 6, top: 5 } },
        { name: 'above an anchor with no room below, inside the right edge', placement: Anchored.make({ anchor: { x: 37, y: 17, width: 3, height: 2 }, align: 'start' }), expected: { left: 28, top: 13 } },
        { name: 'beside an anchor', placement: Anchored.make({ anchor: { x: 2, y: 5, width: 3, height: 1 }, side: 'right', align: 'start', sideOffset: 1 }), expected: { left: 6, top: 5 } },
    ])(
        'places a popover $name and takes its click there',
        Effect.fnUntraced(function* ({ placement, expected }) {
            const { provide, click, frame } = yield* mountTui(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const answer = yield* opening(open({ ...panel('Popover'), placement, kind: 'popover' }));
            yield* frame;
            assert.deepStrictEqual(origins(yield* frame, 'Popover'), [expected]);
            yield* click(expected.left + 1, expected.top);
            assert.strictEqual(yield* Fiber.join(answer), 'Popover');
            assert.notInclude(yield* frame, 'Popover');
        }),
    );

    it.live(
        'keeps an overlay centered in what the sidebars leave free as they and the terminal change size',
        Effect.fnUntraced(function* () {
            const { root, provide, setup, resize } = yield* mountTui(App, { sidebars: [5, 4] }, STAGE);
            const { open } = yield* provide(TuiOverlay);
            yield* opening(open(panel('Panel')));
            const drawnAt = (left: number) => Effect.promise(() => setup.waitForFrame((frame) => origins(frame, 'Panel')[0]?.left === left));
            yield* drawnAt(18);
            root.setProps({ sidebars: [5, 2] });
            yield* drawnAt(17);
            root.setProps({ sidebars: [] });
            yield* drawnAt(14);
            yield* resize(60, STAGE.height);
            yield* drawnAt(24);
        }),
    );

    it.live(
        'leaves focus with the opener of a popover, holds it inside a modal, and returns it on close',
        Effect.fnUntraced(function* () {
            const { provide, setup, press, frame } = yield* mountTui(App, { editing: true }, STAGE);
            const { open } = yield* provide(TuiOverlay);
            yield* frame;
            const focused = () => setup.renderer.currentFocusedRenderable;
            const opener = focused();
            assertTrue(opener !== null);
            const popover = yield* opening(open({ ...panel('Popover'), kind: 'popover' }));
            yield* frame;
            assert.strictEqual(focused(), opener);
            yield* Fiber.interrupt(popover);
            const answer = yield* opening(open(editor));
            yield* frame;
            const modal = focused();
            assertTrue(modal !== null && modal !== opener);
            opener.focus();
            yield* frame;
            assert.strictEqual(focused(), modal);
            yield* press('escape');
            assert.strictEqual(yield* Fiber.join(answer), 'closed');
            yield* frame;
            assert.strictEqual(focused(), opener);
        }),
    );

    it.live(
        'closes a modal whose opener is gone',
        Effect.fnUntraced(function* () {
            const { root, provide, press, frame } = yield* mountTui(App, { editing: true }, STAGE);
            const { open } = yield* provide(TuiOverlay);
            yield* frame;
            const answer = yield* opening(open(editor));
            yield* frame;
            root.setProps({ editing: false });
            yield* frame;
            yield* press('escape');
            assert.strictEqual(yield* Fiber.join(answer), 'closed');
        }),
    );
});
