import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Overlay } from '@rasm/web-ui/overlay/host';
import { Effect, Fiber, Layer, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { Toaster } from 'effect/ui/kit';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [MODELS] --------------------------------------------------------------------------

const OverlaySurface = Html.component({ name: 'OverlaySurface', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.div.children(h.button.attrs({ type: 'button' }).children('Open export'), Overlay.Host(h, {})),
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
    'opens and closes Overlay.Host Confirm and Toasts and restores focus',
    Effect.fnUntraced(
        function* () {
            const container = yield* createMainContainer;
            yield* BrowserHost.mountEffect(OverlaySurface, {}, container, { head: false });

            const trigger = yield* queryHtml(container, 'button');
            yield* Effect.sync(() => {
                trigger.focus();
            });

            const confirmed = yield* Effect.forkChild(Overlay.Confirm.open({ title: 'Remove sheet?', body: 'This cannot be undone', accept: 'Delete', reject: 'Keep', destructive: true }));

            const alertDialog = page.getByRole('alertdialog', { name: 'Remove sheet?' });
            yield* Effect.promise(() => expect.element(alertDialog).toBeVisible());
            yield* Accessibility.assert(container);

            yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Delete' })));
            assert.isTrue(yield* Fiber.join(confirmed));
            yield* Effect.promise(() => expect.element(alertDialog).not.toBeInTheDocument());
            yield* Effect.promise(() => expect.poll(() => document.activeElement === trigger).toBe(true));

            const toaster = yield* Toaster;
            yield* toaster.add({ id: 'saved', title: 'Drawing saved', description: 'A-102.pdf' });
            const toastDialog = page.getByRole('dialog', { name: 'Drawing saved' });
            yield* Effect.promise(() => expect.element(toastDialog).toBeVisible());
            yield* Accessibility.assert(container);
            yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Close' })));
            yield* Effect.promise(() => expect.element(toastDialog).not.toBeInTheDocument());
        },
        Effect.scoped,
        Effect.provide(Layer.merge(Layer.effectContext(Overlay.make), Toaster.layer).pipe(Layer.provideMerge(AtomRegistry.layer))),
    ),
);

it.effect(
    'hydrates OverlaySurface via Ssr.ssr',
    Effect.fnUntraced(
        function* () {
            const overlaySsr = yield* Ssr.ssr(OverlaySurface, {});
            assert.include(overlaySsr.adopted, '/OverlaySurface');
        },
        Effect.scoped,
        Effect.provide(Layer.merge(Layer.effectContext(Overlay.make), Toaster.layer).pipe(Layer.provideMerge(AtomRegistry.layer), Layer.provideMerge(TestHost.layer()))),
    ),
);
