import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Effect, Function, Schema } from 'effect';
import { Html, HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [MODELS] --------------------------------------------------------------------------

const DialogFixture = Html.component({ name: 'DialogFixture', props: OverlayDialog.props, model: Schema.Null, message: OverlayDialog.events, events: OverlayDialog.events }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => OverlayDialog(h, { props: h.props, onEmit: Function.identity, slots: { body: h.p('Export controls') } }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'explains refusal accessibly, marks presentation and surface, and does not emit dismissal while refused',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(DialogFixture, { open: true, title: 'Export drawing', description: 'A render is in progress', refusal: 'Wait for export', presentation: 'sheet', surface: 'glass' });
        const dialog = HtmlLocator.role('dialog', { name: 'Export drawing' });
        const close = HtmlLocator.role('button', { name: 'Close' });
        yield* play.expect(dialog).toHaveAttributes({ 'data-overlay-presentation': 'sheet', 'data-surface': 'glass' });
        yield* play.expect(close).toHaveAttribute('aria-disabled', 'true');
        yield* play.expect(Locator.attr('data-overlay-refusal')).toHaveText('Wait for export');
        yield* play.fire(close, 'click');
        yield* play.expectIgnored();
        assert.deepStrictEqual(
            play.root.emitted.filter((event) => event._tag === 'RequestedClose'),
            [],
        );
        play.root.setProps({ open: true, title: 'Export drawing', description: 'A render is in progress' });
        yield* play.expect(close).toHaveAttribute('aria-disabled', false);
        yield* play.expect(Locator.attr('data-overlay-refusal')).toBeAbsent();
        yield* play.click(close);
        assert.deepStrictEqual(
            play.root.emitted.filter((event) => event._tag === 'RequestedClose'),
            [{ _tag: 'RequestedClose', reason: 'close-press' }],
        );
    }, Effect.provide(TestHost.layer())),
);

it.live(
    'server-renders DialogFixture into valid HTML',
    Effect.fnUntraced(function* () {
        const rendered = yield* HtmlServer.renderToHtml(DialogFixture, { open: false, title: 'Export drawing', description: 'Choose output format' });
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Dialog</title></head><body><!--app-html--></body></html>', rendered));
    }, Effect.provide(TestHost.layer())),
);
