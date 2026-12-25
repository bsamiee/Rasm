import { hydrate } from '@rasm/web-hosting/html/hydrate.browser';
import { Effect, Layer } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { BrowserRouter } from 'effect/ui/html';
import { Labels } from '#/model/labels';
import { SitePage } from '#/site/page';
import { SiteRoute } from '#/site/route';
import 'virtual:@rasm/web-ui/theme.css';
import '#/site/page.css';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

hydrate(SitePage, {
    mount: {
        fallback: (_, h) =>
            h.main
                .class('entry-empty')
                .attr('role', 'alert')
                .children(h.h1(Labels.siteName), h.p('This page stopped working'), h.a.class('button').attrs({ href: '', rel: 'external' }).children('Load page again')),
    },
}).pipe(Layer.effectDiscard, Layer.provide([AtomRegistry.layer, BrowserRouter.layer({ routes: SiteRoute, focus: false, restore: false })]), Layer.launch, Effect.runFork);
