import { expect, it } from '@effect/vitest';
import { Portfolio } from '@rasm/portfolio/model/portfolio';
import { Site } from '@rasm/portfolio/site/page';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { SiteRoute } from '@rasm/portfolio/site/route';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Effect, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Router } from 'effect/ui';
import { HtmlServer } from 'effect/ui/html';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([SiteCases.visitor, SiteCases.signedIn, SiteCases.project, SiteCases.unpublishedProject, SiteCases.unknownAddress, SiteCases.empty, SiteCases.storedBlanks, SiteCases.storedPlacements, SiteCases.carouselControls])(
    'server-renders $name into a valid HTML document without render failures',
    Effect.fnUntraced(function* ({ props }) {
        const bootstrap = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const rendered = yield* HtmlServer.renderToHtml(Site, bootstrap, { includeProps: true }).pipe(Effect.provide(Layer.merge(AtomRegistry.layer, Router.static({ routes: SiteRoute, url: SiteRoute.print(bootstrap.route) }))));

        expect(rendered.failures).toStrictEqual([]);

        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>', rendered));
    }),
);

it.effect(
    'keeps the page of a placed document and the file of a placed video through an encode and decode of its document',
    Effect.fnUntraced(function* () {
        const { props } = SiteCases.storedPlacements;
        const { published } = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const wire = yield* Schema.encodeEffect(Portfolio.Document)(published);
        const restored = yield* Schema.decodeEffect(Portfolio.Document)(wire);

        expect(wire.portfolio).toMatchObject({
            entries: [
                {
                    compositions: [
                        {
                            items: [
                                { kind: 'pdf', assetId: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d', page: 2 },
                                { kind: 'video', assetId: 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e', poster: { assetId: '6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f' } },
                            ],
                        },
                    ],
                },
            ],
        });
        expect(
            restored.portfolio.entries
                .flatMap(({ compositions }) => compositions)
                .flatMap(({ items }) => items)
                .map((item) => (item.kind === 'pdf' ? item.page : item.asset.name)),
        ).toStrictEqual([{ width: 800, height: 600, number: 2 }, 'walkthrough.mp4']);
    }),
);
