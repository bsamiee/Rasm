import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { MouseButtons, type TestRendererSetup } from '@opentui/core/testing';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiOverlay } from '@rasm/tui/overlay';
import { TuiToasts } from '@rasm/tui/overlays/toasts';
import { TuiScreen } from '@rasm/tui/screen';
import { TuiTheme } from '@rasm/tui/theme';
import { Effect, Fiber, Option, Schema, Semaphore } from 'effect';
import { TestApp } from '#/test-app';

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
                    .onMount(TuiScreen.reserve({ side: 'left' })),
            ),
            h.props.editing === true && Editor(h, {}),
            h.box.on('mousedown', 'clicked').children(h.text(`count:${count}`)),
        ),
});

const GroundName = OpenTui.component({ name: 'GroundName', model: Schema.Null, message: Schema.Never, reads: TuiTheme.reads }).make({ init: () => null, update: ($) => $.model, view: (h) => h.text(TuiTheme.from(h.reads).ground) });

const Waiting = OpenTui.component({ name: 'Waiting', model: Schema.Null, message: Schema.Never, reads: { entries: TuiOverlay.shared.entries } }).make({ init: () => null, update: ($) => $.model, view: (h) => h.text(`waiting:${h.reads.entries.map(({ kind }) => kind).join(',')}`) });

const panel = (title: string) => ({ content: Panel, props: { title }, resolve: Option.some<string>, lane: Semaphore.makeUnsafe(1) });

const editor = { content: Editor, props: {}, resolve: Option.none<string>, close: () => Effect.succeedSome('closed') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const openOverlay = <A, E, R>(open: Effect.Effect<A, E, R>) => Effect.forkChild(open, { startImmediately: true });

const origins = (frame: string, text: string) => frame.split('\n').flatMap((row, top) => (row.includes(text) ? [{ left: row.indexOf(text), top }] : []));

// --- [TESTS] ---------------------------------------------------------------------------

describe('Overlay', () => {
    it.live(
        'gives a key to the top overlay, keeps it from everything beneath a dialog, and leaves it to the content beneath a popover',
        Effect.fnUntraced(function* () {
            const { provide, press, frame } = yield* TestApp.rendered(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const popover = yield* openOverlay(open({ ...panel('Popover'), kind: 'popover' }));
            const locked = yield* openOverlay(open({ ...editor, close: undefined }));
            const dialog = yield* openOverlay(open(panel('Dialog')));
            yield* frame;
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(dialog), 'Dialog');
            yield* press('return');
            assert.include(yield* frame, 'Popover');
            const above = yield* openOverlay(open({ ...panel('Above'), kind: 'popover' }));
            const toast = yield* openOverlay(open({ ...editor, kind: 'toast' }));
            yield* frame;
            yield* press('return escape');
            assert.deepStrictEqual([yield* Fiber.join(above), yield* Fiber.join(toast)], ['Above', 'closed']);
            yield* Fiber.interrupt(locked);
            yield* frame;
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(popover), 'Popover');
            assert.include(yield* frame, 'count:0');
            yield* openOverlay(open({ ...editor, kind: 'popover' }));
            yield* frame;
            yield* press('return');
            assert.include(yield* frame, 'count:1');
        }),
    );

    it.live(
        'draws a toast above the page and beneath the dialog that waits, and leaves both clickable',
        Effect.fnUntraced(function* () {
            const { provide, act, setup, frame, click, press } = yield* TestApp.rendered(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const notice = yield* openOverlay(open({ ...panel('Notice'), kind: 'toast', placement: Aligned.make({ vertical: 'start' }) }));
            yield* act(() => setup.mockMouse.click(1, 0));
            assert.include(yield* frame, 'count:1');
            const dialog = yield* openOverlay(open({ ...panel('Dialog'), placement: Aligned.make({ vertical: 'start' }) }));
            const coveredFrame = yield* frame;
            assert.deepStrictEqual([coveredFrame.includes('Notice'), coveredFrame.includes('Dialog')], [false, true]);
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(dialog), 'Dialog');
            yield* click('Notice');
            assert.strictEqual(yield* Fiber.join(notice), 'Notice');
        }),
    );

    it.live.each([
        { name: 'Escape', reason: 'escape-key', leave: ({ press }: { readonly press: (key: string) => Effect.Effect<void> }) => press('escape') },
        { name: 'a click outside', reason: 'outside-press', leave: ({ act, setup }: { readonly act: (step: () => unknown) => Effect.Effect<void>; readonly setup: Pick<TestRendererSetup, 'mockMouse'> }) => act(() => setup.mockMouse.click(1, 0)) },
    ])(
        'closes the top overlay alone on $name, telling it why, and neither one that vetoes nor one with no way to close',
        Effect.fnUntraced(function* ({ reason, leave }) {
            const app = yield* TestApp.rendered(App, {}, STAGE);
            const { open } = yield* app.provide(TuiOverlay);
            const locked = yield* openOverlay(open(panel('Locked')));
            yield* app.frame;
            yield* leave(app);
            assert.include(yield* app.frame, 'Locked');
            yield* Fiber.interrupt(locked);
            const vetoing = yield* openOverlay(open({ ...panel('Vetoing'), close: () => Effect.succeedNone }));
            const closing = yield* openOverlay(open({ ...panel('Closing'), close: Effect.succeedSome<string> }));
            yield* app.frame;
            yield* leave(app);
            assert.strictEqual(yield* Fiber.join(closing), reason);
            yield* app.frame;
            yield* leave(app);
            const currentFrame = yield* app.frame;
            assert.include(currentFrame, 'Vetoing');
            assert.include(currentFrame, 'count:0');
            yield* Fiber.interrupt(vetoing);
        }),
    );

    it.live(
        'closes a popover on a click outside it, which the page takes as well, and on no press that starts or ends elsewhere',
        Effect.fnUntraced(function* () {
            const { provide, act, setup, frame, find, type } = yield* TestApp.rendered(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const answer = yield* openOverlay(open({ ...editor, kind: 'popover', close: Effect.succeedSome<string> }));
            yield* frame;
            yield* type('draft');
            const [draft] = yield* find('draft');
            assertTrue(draft !== undefined);
            yield* act(() => setup.mockMouse.click(30, 0, MouseButtons.RIGHT));
            yield* act(() => setup.mockMouse.drag(draft.x, draft.y, 30, 0));
            yield* act(() => setup.mockMouse.drag(30, 0, draft.x, draft.y));
            assert.include(yield* frame, 'draft');
            yield* act(() => setup.mockMouse.click(1, 0));
            assert.strictEqual(yield* Fiber.join(answer), 'outside-press');
            assert.include(yield* frame, 'count:1');
        }),
    );

    it.live(
        'shows by shape which of two dialogs takes the keys, and fits both on a terminal narrower than their titles',
        Effect.fnUntraced(function* () {
            const { provide, rows, press } = yield* TestApp.rendered(App, {}, { width: 24, height: 20, theme: {} });
            const { open } = yield* provide(TuiOverlay);
            const titled = (title: string, vertical: 'start' | 'end') => open({ ...panel(title), box: { title: `${title} the production database` }, placement: Aligned.make({ vertical }) });
            const beneath = yield* openOverlay(titled('Drop', 'end'));
            const top = yield* openOverlay(titled('Keep', 'start'));
            const heavyBorders = Effect.map(rows, (currentRows) => currentRows.filter((row) => row.includes('┏')));
            const currentRows = yield* rows;
            assert.deepStrictEqual(
                currentRows.filter((row) => row.length > 24 || (/[┌┏]/v.test(row) && !/[┐┓]$/v.test(row))),
                [],
            );
            assert.deepStrictEqual(
                (yield* heavyBorders).map((row) => /Drop|Keep/v.exec(row)?.[0]),
                ['Keep'],
            );
            yield* press('return');
            yield* Fiber.join(top);
            assert.deepStrictEqual(
                (yield* heavyBorders).map((row) => /Drop|Keep/v.exec(row)?.[0]),
                ['Drop'],
            );
            yield* Fiber.interrupt(beneath);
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
            const { provide, act, setup, frame } = yield* TestApp.rendered(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const answer = yield* openOverlay(open({ ...panel('Popover'), placement, kind: 'popover' }));
            yield* frame;
            assert.deepStrictEqual(origins(yield* frame, 'Popover'), [expected]);
            yield* act(() => setup.mockMouse.click(expected.left + 1, expected.top));
            assert.strictEqual(yield* Fiber.join(answer), 'Popover');
            assert.notInclude(yield* frame, 'Popover');
        }),
    );

    it.live(
        'keeps an overlay centered in what the sidebars leave free as they and the terminal change size',
        Effect.fnUntraced(function* () {
            const { root, provide, setup, act } = yield* TestApp.rendered(App, { sidebars: [5, 3] }, STAGE);
            const { open } = yield* provide(TuiOverlay);
            yield* openOverlay(open(panel('Panel')));
            const drawnAt = (left: number) => Effect.promise(() => setup.waitForFrame((frame) => origins(frame, 'Panel')[0]?.left === left));
            yield* drawnAt(18);
            root.setProps({ sidebars: [5, 1] });
            yield* drawnAt(17);
            root.setProps({ sidebars: [] });
            yield* drawnAt(14);
            yield* act(() => setup.resize(60, STAGE.height));
            yield* drawnAt(24);
        }),
    );

    it.live(
        'leaves focus with the opener of a popover, holds it inside a dialog, and returns it on close',
        Effect.fnUntraced(function* () {
            const { provide, setup, press, frame } = yield* TestApp.rendered(App, { editing: true }, STAGE);
            const { open } = yield* provide(TuiOverlay);
            yield* frame;
            const focused = () => setup.renderer.currentFocusedRenderable;
            const opener = focused();
            assertTrue(opener !== null);
            const popover = yield* openOverlay(open({ ...panel('Popover'), kind: 'popover' }));
            yield* frame;
            assert.strictEqual(focused(), opener);
            yield* Fiber.interrupt(popover);
            const answer = yield* openOverlay(open(editor));
            yield* frame;
            const dialog = focused();
            assertTrue(dialog !== null && dialog !== opener);
            opener.focus();
            yield* frame;
            assert.strictEqual(focused(), dialog);
            yield* press('escape');
            assert.strictEqual(yield* Fiber.join(answer), 'closed');
            yield* frame;
            assert.strictEqual(focused(), opener);
        }),
    );

    it.live(
        'closes a dialog whose opener is gone',
        Effect.fnUntraced(function* () {
            const { root, provide, press, frame } = yield* TestApp.rendered(App, { editing: true }, STAGE);
            const { open } = yield* provide(TuiOverlay);
            yield* frame;
            const answer = yield* openOverlay(open(editor));
            yield* frame;
            root.setProps({ editing: false });
            yield* frame;
            yield* press('escape');
            assert.strictEqual(yield* Fiber.join(answer), 'closed');
        }),
    );

    it.live(
        'keeps a focused draft through a resize, and leaves presses to the content while nothing is open',
        Effect.fnUntraced(function* () {
            const { setup, act, frame } = yield* TestApp.rendered(App, { editing: true }, STAGE);
            yield* act(() => setup.mockInput.typeText('ab'));
            yield* act(() => setup.mockInput.pasteBracketedText('cd'));
            yield* act(() => setup.resize(50, 6));
            assert.include(yield* frame, 'abcd');
            yield* act(() => setup.mockMouse.click(13, 0));
            assert.include(yield* frame, 'count:1');
        }),
    );

    it.live(
        'names the overlays that wait to a page that dims beneath them, without the toasts',
        Effect.fnUntraced(function* () {
            const { provide, rows } = yield* TestApp.rendered(Waiting, {}, { ...STAGE, toasts: { limit: 2 } });
            const waiting = Effect.map(rows, ([first]) => first);
            const { open } = yield* provide(TuiOverlay);
            yield* provide(TuiToasts.use(({ add }) => add({ title: 'Saved' })));
            assert.strictEqual(yield* waiting, 'waiting:');
            const popover = yield* openOverlay(open({ ...panel('Popover'), kind: 'popover' }));
            const dialog = yield* openOverlay(open(panel('Dialog')));
            assert.strictEqual(yield* waiting, 'waiting:popover,dialog');
            yield* Fiber.interruptAll([popover, dialog]);
            assert.strictEqual(yield* waiting, 'waiting:');
        }),
    );

    it.live(
        'paints a dialog over a dialog on a ground of its own, toasts or not',
        Effect.fnUntraced(function* () {
            const { provide, frame } = yield* TestApp.rendered(App, {}, STAGE);
            const { open } = yield* provide(TuiOverlay);
            const overlayRequest = { ...panel(''), content: GroundName, props: {}, resolve: Option.none<string> };
            yield* openOverlay(open({ ...overlayRequest, placement: Aligned.make({ vertical: 'start' }) }));
            const first = yield* frame;
            yield* openOverlay(open({ ...overlayRequest, lane: Semaphore.makeUnsafe(1), placement: Aligned.make({ vertical: 'end' }) }));
            const both = yield* frame;
            assert.deepStrictEqual(
                [first, both].map((currentFrame) => ['overlay', 'elevated'].filter((ground) => currentFrame.includes(ground))),
                [['overlay'], ['overlay', 'elevated']],
            );
        }),
    );
});
