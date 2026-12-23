import { expect, it } from '@effect/vitest';
import { Site } from '@rasm/portfolio/site/page';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Effect } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlServer } from 'effect/ui/html';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks, SiteCases.storedPlacements, SiteCases.carouselControls])(
    'server-renders $name into a valid HTML document without render failures',
    Effect.fnUntraced(function* ({ props }) {
        const bootstrap = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const rendered = yield* HtmlServer.renderToHtml(Site, bootstrap, { includeProps: true }).pipe(Effect.provide(AtomRegistry.layer));

        expect(rendered.failures).toStrictEqual([]);

        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>', rendered));
    }),
);
