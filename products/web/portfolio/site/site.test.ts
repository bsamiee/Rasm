import { describe, expect, it } from '@effect/vitest';
import { HtmlValidation } from '@rasm/web-ui/testing/html-validate';
import { Effect, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';
import { Bootstrap } from '#/model/api';
import { Entry, Portfolio } from '#/model/portfolio';
import { Site } from '#/site/site';
import { SiteCases } from '#/site/site.cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const template = '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProps = (props: (typeof SiteCases)[keyof typeof SiteCases]['props']): Bootstrap => Option.getOrThrow(Option.liftPredicate(props, (value): value is Bootstrap => !Effect.isEffect(value)));

const renderDocument = Effect.fnUntraced(function* (props: (typeof SiteCases)[keyof typeof SiteCases]['props']) {
    const rendered = yield* HtmlServer.renderToHtml(Site, readProps(props), { includeProps: true }).pipe(Effect.provide(AtomRegistry.layer));
    return { failures: rendered.failures, documentHtml: HtmlServer.document(template, rendered) };
});

const placementSummary = (bootstrap: Bootstrap) =>
    bootstrap.published.portfolio.entries
        .flatMap(({ compositions }) => compositions)
        .flatMap(({ items }) => items)
        .map((item) => (item.kind === 'pdf' ? item.page : item.asset.name));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Site SSR and state transitions', () => {
    it.effect('produces valid HTML documents across visitor, signed-in, empty, and stored cases', () =>
        Effect.gen(function* () {
            for (const item of [SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks, SiteCases.storedPlacements, SiteCases.carouselControls]) {
                const { failures, documentHtml } = yield* renderDocument(item.props);

                expect(failures).toStrictEqual([]);

                yield* HtmlValidation.assertValid(documentHtml);
            }
        }),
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
            const jointsId = Entry.fields.id.make('0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d');
            const encodedPortfolio = yield* Schema.encodeEffect(Portfolio)(Portfolio.make({ name: ' Studio Rasm ', introduction: '  ', entries: [Entry.make({ id: jointsId, kind: 'study', title: 'Timber Joints ' })] }));

            expect(encodedPortfolio).toStrictEqual({
                name: 'Studio Rasm',
                entries: [{ id: jointsId, kind: 'study', title: 'Timber Joints', compositions: [] }],
            });

            const placements = readProps(SiteCases.storedPlacements.props);
            const roundTripped = yield* Schema.encodeEffect(Bootstrap)(placements).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Bootstrap)));

            expect(placementSummary(roundTripped)).toStrictEqual([{ width: 800, height: 600, number: 2 }, 'walkthrough.mp4']);
        }),
    );

    it.effect('handles index jump interaction in TestHost', () =>
        Effect.scoped(
            Effect.gen(function* () {
                const play = yield* HtmlPlay.fromCase(SiteCases.visitor);
                yield* play.expect(Locator.tag('h1')).toHaveText('Selectedwork.');
                yield* play.click(HtmlLocator.role('link', { name: 'Timber Joints' }));
                yield* play.expect(HtmlLocator.role('link', { name: 'Timber Joints' })).toHaveAttribute('aria-current', 'location');
            }),
        ).pipe(Effect.provide(TestHost.layer())),
    );
});
