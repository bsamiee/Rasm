import { expect, it } from '@effect/vitest';
import { Site } from '@rasm/portfolio/site/page';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import type { SiteState } from '@rasm/portfolio/site/state';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Effect, Option } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlServer } from 'effect/ui/html';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks, SiteCases.storedPlacements, SiteCases.carouselControls])(
    'server-renders case %# into a valid HTML document without render failures',
    Effect.fnUntraced(function* ({ props }) {
        const bootstrap = yield* Effect.fromOption(Option.liftPredicate(props, (value): value is typeof SiteState.Bootstrap.Type => !Effect.isEffect(value)));
        const rendered = yield* HtmlServer.renderToHtml(Site, bootstrap, { includeProps: true }).pipe(Effect.provide(AtomRegistry.layer));

        expect(rendered.failures).toStrictEqual([]);

        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>', rendered));
    }),
);
