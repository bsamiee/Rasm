import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Overlay, OverlayConfirm } from '@rasm/web-ui/overlay/host';
import { Effect, Fiber, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { Toaster } from 'effect/ui/kit';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetPage = Html.component({ name: 'SheetPage', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => h.div.children(h.button.attrs({ type: 'button' }).children('Remove'), Overlay.Host(h, {})) });

const overlays = Overlay.make.pipe(Layer.effectContext, Layer.merge(Toaster.layer), Layer.provideMerge(AtomRegistry.layer));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'returns focus to the button that had it once a confirmation is accepted',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(SheetPage, {}, container, { head: false });
        const trigger = page.getByRole('button', { name: 'Remove' });
        yield* Effect.promise(() => userEvent.click(trigger));
        const confirmed = yield* Effect.forkChild(OverlayConfirm.open({ title: 'Remove sheet?', body: 'This cannot be undone', accept: 'Delete', reject: 'Keep', destructive: true }));
        const confirmation = page.getByRole('alertdialog', { name: 'Remove sheet?' });
        yield* Effect.promise(() => expect.element(confirmation).toBeVisible());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([{ rule: 'aria-hidden-focus', outcome: 'incomplete', target: 'button[aria-hidden="true"]', reasons: ['Check that focusable elements are not tabbable in the current state'] }]);

        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Delete' })));
        assert.isTrue(yield* Fiber.join(confirmed));
        yield* Effect.promise(() => expect.element(confirmation).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(trigger).toHaveFocus());
    }, Effect.provide(overlays)),
);

it.live(
    'shows a toast accessibly and removes it when closed',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(SheetPage, {}, container, { head: false });
        const toaster = yield* Toaster;
        yield* toaster.add({ id: 'saved', title: 'Drawing saved', description: 'A-102.pdf' });
        const toast = page.getByRole('dialog', { name: 'Drawing saved' });
        yield* Effect.promise(() => expect.element(toast).toBeVisible());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Close' })));
        yield* Effect.promise(() => expect.element(toast).not.toBeInTheDocument());
    }, Effect.provide(overlays)),
);

it.effect(
    'hydrates server-rendered markup without replacing it',
    Effect.fnUntraced(
        function* () {
            const { adopted } = yield* Ssr.ssr(SheetPage, {});
            assert.include(adopted, '/SheetPage');
        },
        Effect.provide(overlays.pipe(Layer.provideMerge(TestHost.layer()))),
    ),
);
