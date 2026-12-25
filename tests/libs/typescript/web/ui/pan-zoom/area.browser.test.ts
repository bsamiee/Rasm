import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { PanZoomArea } from '@rasm/web-ui/pan-zoom/area';
import { MoveHandle } from '@rasm/web-ui/pan-zoom/move-handle';
import { PanZoomOverview } from '@rasm/web-ui/pan-zoom/overview';
import { PanZoomTransform } from '@rasm/web-ui/pan-zoom/transform';
import { Effect, Number, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const sheet = Box.make({ x: 0, y: 0, width: 640, height: 480 });

const Message = UiSchema.TaggedEnum({ Changed: { transform: PanZoomTransform }, Moved: { delta: Point } });

const Board = Html.component({ name: 'Board', props: Schema.Struct({ start: Schema.optionalKey(PanZoomTransform) }), model: Schema.Struct({ transform: Schema.optionalKey(PanZoomTransform), note: Box, changes: Schema.Int }), message: Message }).make({
    init: ({ props: { start } }) => ({ ...(start !== undefined && { transform: start }), note: Box.make({ x: 40, y: 40, width: 80, height: 40 }), changes: 0 }),
    update: { Changed: ($, { transform }) => $.evolve({ transform, changes: $.model.changes + 1 }), Moved: ($, { delta }) => $.evolve({ note: $.model.note.translate(delta) }) },
    view: (h, { transform, note, changes }) =>
        MotionPolicy(h, {
            props: { policy: 'reduced' },
            view: ({ region }) =>
                region(h.div).children(
                    PanZoomArea(h, {
                        props: PanZoomArea.Options.make({ label: 'Site plan', bounds: sheet, ...(transform !== undefined && { transform }) }),
                        onEmit: { Changed: (event) => Message.Changed(event) },
                        view: ({ frame, plane, content, actions, level }) =>
                            h.div.children(
                                frame(h.div.attr('data-testid', 'frame').style({ width: 'var(--test-width, 320px)', height: '240px' })).children(
                                    plane(h.div).children(
                                        content(h.div.attr('data-testid', 'sheet').style({ background: 'lightgray' })),
                                        MoveHandle(h, {
                                            key: 'note',
                                            props: MoveHandle.Options.make({ id: 'note', label: 'Move note', box: note }),
                                            onEmit: { Dragged: () => undefined, Moved: ({ delta }) => Message.Moved({ delta }) },
                                            view: ({ item, handle }) => item(h.div.attr('data-testid', 'note')).children(handle(h.button.style({ width: '100%', height: '100%' })).children('Move note')),
                                        }),
                                        h.button.attrs({ ...PanZoomArea.place(PanZoomArea.Placement.cases.Bounds.make({ box: Box.make({ x: 560, y: 440, width: 60, height: 30 }) })), type: 'button' }).children('Exit'),
                                    ),
                                ),
                                actions.out.part(h.button),
                                actions.fit.part(h.button).children('Show all'),
                                actions.in.part(h.button),
                                h.output(level, ' ', `${changes}`),
                                PanZoomOverview(h, {
                                    key: 'map',
                                    props: PanZoomOverview.Options.make({ label: 'Map of the plan', bounds: sheet }),
                                    view: ({ map, plane: drawing, view }) => map(h.div.attr('data-testid', 'map').style({ position: 'fixed', top: '300px', left: '20px', width: '160px', height: '120px' })).children(drawing(h.svg).children(view(h.rect))),
                                }),
                            ),
                    }),
                ),
        }),
});

const open = Effect.fnUntraced(function* (start?: PanZoomTransform, attributes: Partial<HTMLElement> = {}) {
    const container = yield* attachElement('main', attributes);
    yield* BrowserHost.mountEffect(Board, start === undefined ? {} : { start }, container, { head: false });
    const measure = (name: string) => () => {
        const { left, top, width, height } = page.getByTestId(name).element().getBoundingClientRect();
        const corner = page.getByTestId('frame').element().getBoundingClientRect();
        return [left - corner.left, top - corner.top, width, height].map(Number.round(1));
    };
    const pointTo = (name: string, x: number, y: number) => {
        const { left, top } = page.getByTestId(name).element().getBoundingClientRect();
        return { coords: { x: left + x, y: top + y } };
    };
    yield* Effect.promise(() => vi.waitUntil(() => page.getByTestId('frame').element().matches('[style*="touch-action"]')));
    return { container, measure, pointTo };
});

const expectSettled = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 2000 }).toStrictEqual(value));

const status = () => page.getByRole('status').element().textContent;

const centered = PanZoomTransform.make({ center: { x: 320, y: 240 }, scale: 1 });

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(['ltr', 'rtl'])('fits the sheet again when its viewport narrows, reports no change, and lets a finger scroll the page (%s)', (dir) =>
    Effect.gen(function* () {
        const { container, measure } = yield* open(undefined, { dir });
        yield* expectSettled(measure('sheet'), [0, 0, 320, 240]);
        container.style.setProperty('--test-width', '200px');
        yield* expectSettled(measure('sheet'), [0, 45, 200, 150]);
        yield* expectSettled(status, '31% 0');
        assert.strictEqual(getComputedStyle(page.getByTestId('frame').element()).touchAction, 'pan-x pan-y');

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.live(
    'keeps the sheet under the mouse while its caller stores the transform, and reports one change at release',
    Effect.fnUntraced(function* () {
        const { measure, pointTo } = yield* open(centered);
        yield* expectSettled(measure('sheet'), [-160, -120, 640, 480]);
        yield* Effect.promise(() => userEvent.pointer([{ ...pointTo('frame', 100, 200), keys: '[MouseLeft>]' }, pointTo('frame', 130, 190), pointTo('frame', 160, 160)]));
        yield* expectSettled(measure('sheet'), [-100, -160, 640, 480]);
        assert.strictEqual(status(), '100% 0');
        yield* Effect.promise(() => userEvent.pointer([pointTo('frame', 300, 160), { keys: '[/MouseLeft]' }]));
        yield* expectSettled(status, '100% 1');
        assert.deepStrictEqual(measure('sheet')(), [0, -160, 640, 480]);
    }),
);

it.live(
    'returns to its first transform when Escape is pressed during a drag, and ignores the rest of that drag',
    Effect.fnUntraced(function* () {
        const { measure, pointTo } = yield* open(centered);
        yield* expectSettled(measure('sheet'), [-160, -120, 640, 480]);
        yield* Effect.promise(() => userEvent.click(page.getByRole('group', { name: 'Site plan' }), { position: { x: 300, y: 100 } }));
        yield* Effect.promise(() => userEvent.pointer([{ ...pointTo('frame', 200, 200), keys: '[MouseLeft>]' }, pointTo('frame', 260, 160)]));
        yield* expectSettled(measure('sheet'), [-100, -160, 640, 480]);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* expectSettled(measure('sheet'), [-160, -120, 640, 480]);
        yield* Effect.promise(() => userEvent.pointer([pointTo('frame', 280, 120), { keys: '[/MouseLeft]' }]));
        assert.deepStrictEqual([measure('sheet')(), status()], [[-160, -120, 640, 480], '100% 0']);
    }),
);

it.live(
    'zooms by keys and by a button that keeps the focus at the largest scale, and shows all for the zero of a Persian keyboard',
    Effect.fnUntraced(function* () {
        const { measure } = yield* open();
        yield* expectSettled(measure('sheet'), [0, 0, 320, 240]);
        const zoomIn = page.getByRole('button', { name: 'Zoom in' });
        zoomIn.element().focus();
        yield* Effect.forEach([1, 2, 3, 4, 5, 6, 7], () => Effect.promise(() => userEvent.keyboard('{Enter}')));
        yield* expectSettled(() => measure('sheet')()[2], 1280);
        yield* Effect.promise(() => expect.element(zoomIn).toHaveAttribute('aria-disabled', 'true'));
        yield* Effect.promise(() => expect.element(zoomIn).toHaveFocus());
        page.getByTestId('frame').element().focus();
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* expectSettled(() => measure('sheet')()[0], -520);
        page.getByTestId('frame')
            .element()
            .dispatchEvent(new KeyboardEvent('keydown', { key: '۰', bubbles: true, cancelable: true }));
        yield* expectSettled(measure('sheet'), [0, 0, 320, 240]);
    }),
);

it.live(
    'reveals a hidden button that receives keyboard focus',
    Effect.fnUntraced(function* () {
        const { measure } = yield* open(centered);
        yield* expectSettled(measure('sheet'), [-160, -120, 640, 480]);
        page.getByRole('button', { name: 'Move note' }).element().focus();
        yield* Effect.promise(() => userEvent.tab());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Exit' })).toHaveFocus());
        yield* expectSettled(measure('sheet'), [-320, -240, 640, 480]);
    }),
);

it.live(
    'reveals the button focused last, though the plane was not drawn since the one before',
    Effect.fnUntraced(function* () {
        const { measure } = yield* open(centered);
        yield* expectSettled(measure('sheet'), [-160, -120, 640, 480]);
        yield* Effect.sync(() => {
            ['Move note', 'Exit'].forEach((name) => {
                page.getByRole('button', { name }).element().focus();
            });
        });
        yield* expectSettled(measure('sheet'), [-320, -240, 640, 480]);
    }),
);

it.live(
    'moves a note under the mouse on a turned and zoomed plane, and by an arrow without moving the plane',
    Effect.fnUntraced(function* () {
        const { measure, pointTo } = yield* open(PanZoomTransform.make({ center: { x: 80, y: 60 }, scale: 1.5, angle: Math.PI / 2 }));
        yield* expectSettled(() => measure('note')().slice(2), [60, 120]);
        const [left = 0, top = 0] = measure('note')();
        const plane = measure('sheet')();
        yield* Effect.promise(() => userEvent.pointer([{ ...pointTo('note', 20, 20), keys: '[MouseLeft>]' }, pointTo('note', 40, 40)]));
        yield* expectSettled(() => measure('note')().slice(0, 2), [left + 20, top + 20]);
        yield* Effect.promise(() => userEvent.pointer([{ keys: '[/MouseLeft]' }]));
        page.getByRole('button', { name: 'Move note' }).element().focus();
        yield* Effect.promise(() => userEvent.keyboard('{Shift>}{ArrowRight}{/Shift}'));
        yield* expectSettled(() => measure('note')().slice(0, 2), [left + 30, top + 20]);
        assert.deepStrictEqual(measure('sheet')(), plane);
    }),
);

it.live(
    'pans while a note is dragged at the edge of the viewport',
    Effect.fnUntraced(function* () {
        const { measure, pointTo } = yield* open(centered);
        yield* expectSettled(measure('note'), [-120, -80, 80, 40]);
        page.getByTestId('frame').element().focus();
        yield* Effect.promise(() => userEvent.keyboard('{Shift>}{ArrowLeft}{ArrowUp}{/Shift}'));
        yield* expectSettled(measure('note'), [40, 40, 80, 40]);
        yield* Effect.promise(() => userEvent.pointer([{ ...pointTo('note', 40, 20), keys: '[MouseLeft>]' }, pointTo('frame', 200, 120), pointTo('frame', 319, 120)]));
        yield* expectSettled(() => measure('sheet')()[0], -320);
        yield* expectSettled(measure('note'), [279, 100, 80, 40]);
        yield* Effect.promise(() => userEvent.pointer([{ keys: '[/MouseLeft]' }]));
        yield* expectSettled(measure('note'), [279, 100, 80, 40]);
    }),
);

it.live(
    'centers the plane where its map is pressed',
    Effect.fnUntraced(function* () {
        const { measure, pointTo } = yield* open(centered);
        yield* expectSettled(measure('sheet'), [-160, -120, 640, 480]);
        yield* Effect.promise(() => userEvent.pointer([{ ...pointTo('map', 50, 40), keys: '[MouseLeft]' }]));
        yield* expectSettled(measure('sheet'), [-40, -40, 640, 480]);
    }),
);
