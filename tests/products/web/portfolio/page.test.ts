import { describe, expect, it } from '@effect/vitest';
import { Portfolio } from '@rasm/portfolio/model/portfolio';
import { Site } from '@rasm/portfolio/site/page';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { SiteState } from '@rasm/portfolio/site/state';
import { assertValidHtml } from '@rasm/testing/html-validate';
import { Effect, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlServer } from 'effect/ui/html';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProps = (props: (typeof SiteCases)[keyof typeof SiteCases]['props']) => Option.getOrThrow(Option.liftPredicate(props, (value): value is typeof SiteState.Bootstrap.Type => !Effect.isEffect(value)));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Site SSR and state transitions', () => {
    it.effect('produces valid HTML documents across visitor, signed-in, empty, and stored cases', () =>
        Effect.forEach(
            [SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks, SiteCases.storedPlacements, SiteCases.carouselControls],
            (item) =>
                HtmlServer.renderToHtml(Site, readProps(item.props), { includeProps: true }).pipe(
                    Effect.provide(AtomRegistry.layer),
                    Effect.tap(({ failures }) => Effect.sync(() => expect(failures).toStrictEqual([]))),
                    Effect.flatMap((rendered) => assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>', rendered))),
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

    it.effect('normalizes stored blanks and round-trips placements through Bootstrap schema', () =>
        Effect.gen(function* () {
            const jointsId = Portfolio.Entry.fields.id.make('0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d');
            const encodedPortfolio = yield* Schema.encodeEffect(Portfolio)(Portfolio.make({ name: ' Studio Rasm ', introduction: '  ', entries: [Portfolio.Entry.make({ id: jointsId, kind: 'study', title: 'Timber Joints ' })] }));

            expect(encodedPortfolio).toStrictEqual({
                name: 'Studio Rasm',
                entries: [{ id: jointsId, kind: 'study', title: 'Timber Joints', compositions: [] }],
            });

            const roundTripped = yield* Schema.encodeEffect(SiteState.Bootstrap)(readProps(SiteCases.storedPlacements.props)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(SiteState.Bootstrap)));

            expect(
                roundTripped.published.portfolio.entries
                    .flatMap(({ compositions }) => compositions)
                    .flatMap(({ items }) => items)
                    .map((item) => (item.kind === 'pdf' ? item.page : item.asset.name)),
            ).toStrictEqual([{ width: 800, height: 600, number: 2 }, 'walkthrough.mp4']);
        }),
    );
});
