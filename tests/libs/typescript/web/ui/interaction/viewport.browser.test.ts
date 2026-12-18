import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Effect, Option, Queue, Ref, Schema, Stream } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';

// --- [MODELS] --------------------------------------------------------------------------

const DrawingViewport = Html.component({ name: 'DrawingViewport', model: Schema.Null, message: Viewport.Events, events: Viewport.Events }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) =>
        Viewport(h, {
            props: Viewport.Options.make({ step: 2, wheel: 0.02, bounds: { minimum: 0.5, maximum: 4 }, keys: true }),
            onEmit: { Changed: (event) => event },
            view: (p) =>
                h.div.children(
                    p
                        .frame(h.div.style({ width: '320px', height: '240px' }))
                        .attr('data-testid', 'frame')
                        .children(
                            p
                                .surface(h.div)
                                .attr('data-testid', 'surface')
                                .children(h.div.style({ width: '400px', height: '300px' }).children('Drawing sheet')),
                        ),
                    p.toolbar(h.div).children(p.zoomOut(h.button).children('Zoom out'), p.reset(h.button).children('Reset'), p.zoomIn(h.button).children('Zoom in')),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'moves focus along its toolbar with arrow keys and doubles or restores the drawing from its buttons',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(DrawingViewport, {}, container, { head: false });
        const reset = page.getByRole('button', { name: 'Reset' });
        const zoomIn = page.getByRole('button', { name: 'Zoom in' });
        const drawingWidth = () => Math.round(page.getByText('Drawing sheet').element().getBoundingClientRect().width);

        yield* Effect.promise(() => userEvent.tab());
        yield* Effect.promise(() => userEvent.tab());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Zoom out' })).toHaveFocus());
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* Effect.promise(() => expect.element(reset).toHaveFocus());
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* Effect.promise(() => expect.element(zoomIn).toHaveFocus());

        yield* Effect.promise(() => userEvent.click(zoomIn));
        yield* Effect.promise(() => expect.poll(drawingWidth).toBe(800));
        yield* Accessibility.assert(container);
        yield* Effect.promise(() => userEvent.click(reset));
        yield* Effect.promise(() => expect.poll(drawingWidth).toBe(400));
    }),
);

it.effect(
    'takes a pinch on the wheel from the page and emits one change of scale',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        const emitted = yield* Queue.make<typeof Viewport.Events.Type>();
        yield* BrowserHost.mountEffect(DrawingViewport, {}, container, {
            head: false,
            onEmit: (event) => {
                Queue.offerUnsafe(emitted, event);
            },
        });
        const frame = page.getByTestId('frame');
        yield* Effect.promise(() => expect.element(frame).toHaveAttribute('data-pannable'));
        yield* Queue.clear(emitted);
        const { left, top } = frame.element().getBoundingClientRect();
        const wheel = new WheelEvent('wheel', { ctrlKey: true, deltaY: -20, deltaMode: WheelEvent.DOM_DELTA_PIXEL, clientX: left + 160, clientY: top + 120, cancelable: true, bubbles: true });
        frame.element().dispatchEvent(wheel);

        assert.isTrue(wheel.defaultPrevented);
        assert.approximately((yield* Queue.take(emitted)).scale, 1.4918, 1e-2);
        assert.deepStrictEqual(yield* Queue.clear(emitted), []);
    }),
);

it.effect(
    'previews a trackpad pinch and drops it without a change when the pinch ends at its starting scale',
    Effect.fnUntraced(function* () {
        const target = yield* attachElement('div');
        target.style.cssText = 'inline-size: 200px; block-size: 160px';
        const { left, top } = target.getBoundingClientRect();
        const gesture = (type: string, scale: number) => target.dispatchEvent(Object.assign(new Event(type, { cancelable: true }), { scale, rotation: 0, clientX: left + 50, clientY: top + 30 }));
        const preview = yield* Ref.make(Option.none<typeof Viewport.Action.Type>());
        const emitted = yield* Queue.make<typeof Viewport.Action.Type>();
        using listeners = vi.spyOn(target, 'addEventListener');
        yield* Viewport.gestures(target, { wheel: 0.02, onPreview: (action) => Ref.set(preview, action) }).pipe(
            Stream.runForEach((action) => Queue.offer(emitted, action)),
            Effect.forkScoped,
        );
        yield* Effect.promise(() => expect.poll(() => listeners.mock.calls.some(([type]) => type === 'gestureend')).toBe(true));

        assert.isFalse(gesture('gesturestart', 1));
        gesture('gesturechange', 1.5);
        yield* Effect.promise(() => expect.poll(() => Ref.getUnsafe(preview)).toMatchObject(Option.some({ _tag: 'Scale', factor: 1.5 })));
        gesture('gestureend', 1);
        yield* Effect.promise(() => expect.poll(() => Ref.getUnsafe(preview)).toStrictEqual(Option.none()));
        assert.deepStrictEqual(yield* Queue.clear(emitted), []);
    }),
);
