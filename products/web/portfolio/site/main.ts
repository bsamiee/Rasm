import { hydrate } from '@rasm/web-hosting/html/hydrate';
import { Appearance } from '@rasm/web-ui/appearance';
import { Effect, Layer } from 'effect';
import { Cookies } from 'effect/http';
import { AtomRegistry } from 'effect/reactivity';
import { BrowserRouter } from 'effect/ui/html';
import { Labels } from '#/model/labels';
import { Site } from '#/site/page';
import { SiteRoute } from '#/site/route';
import 'virtual:@rasm/web-ui/theme.css';
import '#/site/theme.css';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

hydrate(Site, {
    mount: {
        fallback: (_, h) =>
            h.main
                .class('chapter-empty')
                .attr('role', 'alert')
                .children(h.h1(Labels.siteName), h.p('This page stopped working'), h.a.class('button').attrs({ href: '', rel: 'external' }).children('Load page again')),
    },
}).pipe(Layer.effectDiscard, Layer.provide([AtomRegistry.layerOptions({ initialValues: [Appearance.initial({ cookies: Cookies.parseHeader(document.cookie) })] }), BrowserRouter.layer({ routes: SiteRoute, focus: false, restore: false })]), Layer.launch, Effect.runFork);
