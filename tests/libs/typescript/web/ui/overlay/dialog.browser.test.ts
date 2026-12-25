import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ SetOpen: { open: Schema.Boolean } });

const ExportDialog = Html.component({ name: 'ExportDialog', model: Schema.Struct({ open: Schema.Boolean }), message: Message }).make({
    init: () => ({ open: false }),
    update: { SetOpen: ($, { open }) => $.evolve({ open }) },
    view: (h, model) =>
        h.div.children(
            h.button
                .attrs({ type: 'button' })
                .on('click', Message.SetOpen({ open: true }))
                .children('Open export'),
            OverlayDialog(h, { props: { open: model.open, title: 'Export drawing', description: 'Choose output format' }, onEmit: { RequestedClose: () => Message.SetOpen({ open: false }), Settled: () => undefined }, slots: { body: h.p('PDF and SVG packages') } }),
        ),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'closes on Escape and returns focus to the button that opened it',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(ExportDialog, {}, container, { head: false });

        const trigger = page.getByRole('button', { name: 'Open export' });
        yield* Effect.promise(() => userEvent.click(trigger));

        const dialog = page.getByRole('dialog', { name: 'Export drawing' });
        yield* Effect.promise(() => expect.element(dialog).toBeVisible());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([{ rule: 'aria-hidden-focus', outcome: 'incomplete', target: 'button[aria-hidden="true"]', reasons: ['Check that focusable elements are not tabbable in the current state'] }]);

        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* Effect.promise(() => expect.element(dialog).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(trigger).toHaveFocus());
    }, Effect.scoped),
);

it.effect(
    'hydrates server-rendered markup without replacing it',
    Effect.fnUntraced(
        function* () {
            const { adopted } = yield* Ssr.ssr(ExportDialog, {});
            assert.include(adopted, '/ExportDialog');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
