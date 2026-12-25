import { expect, it } from '@effect/vitest';
import { Portfolio } from '@rasm/portfolio/model/portfolio';
import { SitePage } from '@rasm/portfolio/site/page';
import { SitePageCases } from '@rasm/portfolio/site/page.cases';
import { SiteRoute } from '@rasm/portfolio/site/route';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Effect, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Router } from 'effect/ui';
import { HtmlServer } from 'effect/ui/html';
import { Story } from 'effect/ui/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([SitePageCases.visitor, SitePageCases.signedIn, SitePageCases.project, SitePageCases.unpublishedProject, SitePageCases.unknownAddress, SitePageCases.empty, SitePageCases.storedBlanks, SitePageCases.storedPlacements, SitePageCases.carouselControls])(
    'server-renders $name into a valid HTML document without render failures',
    Effect.fnUntraced(function* ({ props }) {
        const bootstrap = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const rendered = yield* HtmlServer.renderToHtml(SitePage, bootstrap, { includeProps: true }).pipe(Effect.provide(Layer.merge(AtomRegistry.layer, Router.static({ routes: SiteRoute, url: SiteRoute.print(bootstrap.route) }))));

        expect(rendered.failures).toStrictEqual([]);

        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body><div id="app"><!--app-html--></div></body></html>', rendered));
    }),
);

it.effect(
    'keeps the page of a placed document and the file of a placed video through an encode and decode of its document',
    Effect.fnUntraced(function* () {
        const { props } = SitePageCases.storedPlacements;
        const { published } = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const wire = yield* Schema.encodeEffect(Portfolio.Document)(published);
        const roundTrip = yield* Schema.decodeEffect(Portfolio.Document)(wire);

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
        expect(roundTrip).toStrictEqual(published);
    }),
);

it.effect(
    'keeps the address a person went on to while the page still says where it came to rest before',
    Effect.fnUntraced(function* () {
        const { props } = SitePageCases.project;
        const { route, ...page } = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const opened = Story.start(SitePage, { ...page, route: SiteRoute.Work({ search: {} }) });
        const top = opened.current.pending.reduce((story, { command }) => story.keepPending(command), opened);
        const rest = { _tag: 'LeftEntry', current: undefined, visibleId: undefined } as const;
        const waiting = top.current.pending.length;

        expect(top.send({ _tag: 'Navigated', route }).send(rest).current.pending).toHaveLength(waiting);
        expect(top.send({ _tag: 'Navigated', route: SiteRoute.Work({ search: {} }) }).send(rest).current.pending).toHaveLength(waiting + 1);
    }),
);
