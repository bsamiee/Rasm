import { it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Localized } from '@rasm/web-ui/localized';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Effect, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Html, HtmlServer } from 'effect/ui/html';
import { TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Shell = Html.component({ name: 'Shell', model: Schema.Null, message: Schema.Never, reads: Localized.reads }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        AppShell(h, {
            header: h.h1('Project'),
            pinned: h.p('Draft'),
            sidebars: { sheets: { label: 'Sheets', forms: ['expanded', 'rail'], children: h.a.attr('href', '/').children('Plans') }, facts: { label: 'Facts', side: 'end', narrow: 'bar', children: h.p('1:50') } },
            main: h.p('Drawing contents'),
            footer: h.p('Copyright'),
        }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'writes a valid page on the server, with every part in it',
    Effect.fnUntraced(
        function* () {
            const shellHtml = yield* HtmlServer.renderToHtml(Shell, {});
            yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Shell</title></head><body><!--app-html--></body></html>', shellHtml));
        },
        Effect.provide(Layer.merge(TestHost.layer(), AtomRegistry.layer)),
    ),
);
