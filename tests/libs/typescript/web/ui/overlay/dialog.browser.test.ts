import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [MODELS] --------------------------------------------------------------------------

const DialogMessage = UiSchema.TaggedEnum({ SetOpen: { open: Schema.Boolean } });

const DialogSurface = Html.component({ name: 'DialogSurface', model: Schema.Struct({ open: Schema.Boolean }), message: DialogMessage }).make({
    init: () => ({ open: false }),
    update: { SetOpen: ($, { open }) => $.evolve({ open }) },
    view: (h, model) =>
        h.div.children(
            h.button
                .attrs({ type: 'button' })
                .on('click', DialogMessage.SetOpen({ open: true }))
                .children('Open export'),
            OverlayDialog(h, { props: { open: model.open, title: 'Export drawing', description: 'Choose output format' }, onEmit: { RequestedClose: () => DialogMessage.SetOpen({ open: false }), Settled: () => undefined }, slots: { body: h.p('PDF and SVG packages') } }),
        ),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'opens and closes OverlayDialog with Escape and restores focus to trigger',
    Effect.fnUntraced(function* () {
        const container = yield* createMainContainer;
        yield* BrowserHost.mountEffect(DialogSurface, {}, container, { head: false });

        const trigger = page.getByRole('button', { name: 'Open export' });
        yield* Effect.promise(() => userEvent.click(trigger));

        const dialog = page.getByRole('dialog', { name: 'Export drawing' });
        yield* Effect.promise(() => expect.element(dialog).toBeVisible());
        yield* Accessibility.assert(container);

        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* Effect.promise(() => expect.element(dialog).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.poll(() => document.activeElement === trigger.element()).toBe(true));
    }, Effect.scoped),
);

it.effect(
    'hydrates DialogSurface via Ssr.ssr',
    Effect.fnUntraced(
        function* () {
            const dialogSsr = yield* Ssr.ssr(DialogSurface, {});
            assert.include(dialogSsr.adopted, '/DialogSurface');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
