import { it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Effect, Schema } from 'effect';
import { Html, HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Shell = Html.component({ name: 'Shell', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => AppShell(h, { props: {}, slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNonEmpty = Schema.decodeUnknownSync(Schema.NonEmptyString);

const attribute = (node: TestHost.TestNode, name: string) => decodeNonEmpty(node.attrs?.[name]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'connects the skip link to the focusable main landmark and exposes header and footer landmarks',
    Effect.fnUntraced(function* () {
        const shell = yield* HtmlPlay.make(Shell, {});
        const main = shell.root.get(HtmlLocator.role('main'));
        yield* shell.expect(HtmlLocator.role('main')).toHaveAttributes({ tabindex: '-1' });
        yield* shell.expect(HtmlLocator.role('link', { name: 'Skip to content' })).toHaveAttribute('href', `#${attribute(main, 'id')}`);
        yield* shell.expect(HtmlLocator.role('banner')).toHaveText('Project');
        yield* shell.expect(HtmlLocator.role('contentinfo')).toHaveText('Copyright');
    }, Effect.provide(TestHost.layer())),
);

it.live(
    'server-renders AppShell into a valid HTML document',
    Effect.fnUntraced(function* () {
        const shellHtml = yield* HtmlServer.renderToHtml(Shell, {});
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Shell</title></head><body><!--app-html--></body></html>', shellHtml));
    }, Effect.provide(TestHost.layer())),
);
