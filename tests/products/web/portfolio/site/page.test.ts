import { describe, expect, it } from '@effect/vitest';
import { Site } from '@rasm/portfolio/site/page';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import type { SiteState } from '@rasm/portfolio/site/state';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Effect, Option } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlServer } from 'effect/ui/html';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProps = (props: (typeof SiteCases)[keyof typeof SiteCases]['props']) => Option.getOrThrow(Option.liftPredicate(props, (value): value is typeof SiteState.Bootstrap.Type => !Effect.isEffect(value)));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Site SSR', () => {
    it.effect('produces valid HTML documents across visitor, signed-in, empty, and stored cases', () =>
        Effect.forEach(
            [SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks, SiteCases.storedPlacements, SiteCases.carouselControls],
            (item) =>
                HtmlServer.renderToHtml(Site, readProps(item.props), { includeProps: true }).pipe(
                    Effect.provide(AtomRegistry.layer),
                    Effect.tap(({ failures }) => Effect.sync(() => expect(failures).toStrictEqual([]))),
                    Effect.flatMap((rendered) => validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>', rendered))),
                ),
            { discard: true },
        ),
    );

    it.effect('renders visitor title, meta description, and work entries cleanly', () =>
        Effect.gen(function* () {
            const rendered = yield* HtmlServer.renderToHtml(Site, readProps(SiteCases.visitor.props), { includeProps: true }).pipe(Effect.provide(AtomRegistry.layer));

            expect(rendered.head).toContain('<title data-eui>Studio Rasm · Architecture</title>');
            expect(rendered.head).toContain('Housing, civic buildings, and studies of timber construction.');
            expect(rendered.html).toContain('Harbour Library');
            expect(rendered.html).toContain('Timber Joints');
            expect(rendered.state['~props']).toBeDefined();
        }),
    );
});
