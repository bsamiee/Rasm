import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Effect, Fiber, Option, Queue, Ref, Schema, Stream } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIEWPORT_OPTIONS = Viewport.Options.make({ step: 2, wheel: 0.02, bounds: { minimum: 0.5, maximum: 4 }, keys: true });

// --- [MODELS] --------------------------------------------------------------------------

const ViewportHost = Html.component({ name: 'ViewportHost', model: Schema.Null, message: Viewport.Events, events: Viewport.Events }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) =>
        Viewport(h, {
            props: VIEWPORT_OPTIONS,
            onEmit: { Changed: (event) => event },
            view: (p) =>
                h.div.children(
                    p.frame(h.div.style({ width: '320px', height: '240px' })).children(p.surface(h.div).children(h.div.style({ width: '400px', height: '300px' }).children('Drawing sheet'))),
                    p.toolbar(h.div).children(p.zoomOut(h.button).children('Zoom out'), p.reset(h.button).children('Reset'), p.zoomIn(h.button).children('Zoom in')),
                ),
        }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const createMainContainer = Effect.acquireRelease(
    Effect.sync(() => {
        const main = document.createElement('main');
        document.body.append(main);
        return main;
    }),
    (main) =>
        Effect.sync(() => {
            main.remove();
        }),
);

const queryHtml = (root: ParentNode, selector: string) => Effect.fromOption(Option.fromNullishOr(root.querySelector(selector)).pipe(Option.filter((node): node is HTMLElement => node instanceof HTMLElement)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'measures real DOM geometry, navigates toolbar, and commits one wheel scale',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const container = yield* createMainContainer;
        const emitted = yield* Effect.acquireRelease(Queue.make<typeof Viewport.Events.Type>(), Queue.shutdown);
        yield* BrowserHost.mountEffect(ViewportHost, {}, container, {
            head: false,
            onEmit: (event) => {
                Queue.offerUnsafe(emitted, event);
            },
        });

        const frame = yield* queryHtml(container, '[data-viewport]');
        const surface = yield* queryHtml(container, '[data-viewport-surface]');
        yield* Effect.promise(() => expect.poll(() => frame.dataset['pannable'] !== undefined).toBe(true));

        const frameRect = frame.getBoundingClientRect();
        assert.approximately(frameRect.width, 320, 1);
        assert.approximately(frameRect.height, 240, 1);

        const zoomOut = page.getByRole('button', { name: 'Zoom out' });
        const reset = page.getByRole('button', { name: 'Reset' });
        const zoomIn = page.getByRole('button', { name: 'Zoom in' });

        const zoomOutButton = yield* Effect.fromOption(Option.liftPredicate(zoomOut.element(), (node): node is HTMLElement => node instanceof HTMLElement));
        yield* Effect.sync(() => {
            zoomOutButton.focus();
        });
        assert.strictEqual(zoomOut.element().getAttribute('tabindex'), '0');
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* Effect.promise(() => expect.poll(() => document.activeElement === reset.element() && reset.element().getAttribute('tabindex') === '0').toBe(true));
        assert.strictEqual(zoomOut.element().getAttribute('tabindex'), '-1');

        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* Effect.promise(() => expect.poll(() => document.activeElement === zoomIn.element() && zoomIn.element().getAttribute('tabindex') === '0').toBe(true));

        yield* Effect.promise(() => userEvent.click(zoomIn));
        yield* Effect.promise(() => expect.poll(() => surface.style.transform).toContain('scale(2)'));
        assert.approximately(surface.getBoundingClientRect().width, 800, 2);

        yield* Effect.promise(() => userEvent.click(reset));
        yield* Effect.promise(() => expect.poll(() => surface.style.transform).toContain('scale(1)'));

        yield* Queue.clear(emitted);
        const wheelEvent = new WheelEvent('wheel', { ctrlKey: true, deltaY: -20, deltaMode: 0, clientX: frameRect.left + 160, clientY: frameRect.top + 120, cancelable: true, bubbles: true });
        yield* Effect.sync(() => {
            frame.dispatchEvent(wheelEvent);
        });
        assert.isTrue(wheelEvent.defaultPrevented);

        const first = yield* Queue.take(emitted);
        assert.approximately(first.scale, Math.exp(0.4), 1e-2);
        assert.deepStrictEqual(yield* Queue.clear(emitted), []);
        yield* Accessibility.assert(container);
    }, Effect.scoped),
);

it.live(
    'resets a pinch preview at unit scale without emitting a transform',
    Effect.fnUntraced(function* () {
        const container = yield* createMainContainer;
        const node = yield* Effect.sync(() => {
            const target = document.createElement('div');
            target.style.width = '200px';
            target.style.height = '160px';
            container.append(target);
            return target;
        });
        const { left, top } = node.getBoundingClientRect();
        const gesture = (type: string, scale: number) => Effect.sync(() => node.dispatchEvent(Object.assign(new Event(type, { cancelable: true }), { scale, rotation: 0, clientX: left + 50, clientY: top + 30 })));
        const preview = yield* Ref.make(Option.none<typeof Viewport.Action.Type>());
        const emitted = yield* Effect.acquireRelease(Queue.make<typeof Viewport.Action.Type>(), Queue.shutdown);
        using listeners = vi.spyOn(node, 'addEventListener');
        const fiber = yield* Viewport.gestures(node, { wheel: 0.02, onPreview: (action) => Ref.set(preview, action) }).pipe(
            Stream.runForEach((action) => Queue.offer(emitted, action)),
            Effect.forkScoped,
        );

        yield* Effect.promise(() => expect.poll(() => listeners.mock.calls.some(([type]) => type === 'gestureend')).toBe(true));
        assert.isFalse(yield* gesture('gesturestart', 1));
        yield* gesture('gesturechange', 1.5);
        yield* Effect.promise(() => expect.poll(() => Ref.getUnsafe(preview)).toMatchObject(Option.some({ _tag: 'Scale', factor: 1.5 })));
        yield* gesture('gestureend', 1);
        yield* Effect.promise(() => expect.poll(() => Ref.getUnsafe(preview)).toStrictEqual(Option.none()));
        yield* Fiber.interrupt(fiber);
        assert.deepStrictEqual(yield* Queue.clear(emitted), []);
    }, Effect.scoped),
);
