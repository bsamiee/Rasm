import { Workload } from '@rasm/bench/workload';
import { SitePage } from '@rasm/portfolio/site/page';
import { SitePageCases } from '@rasm/portfolio/site/page.cases';
import { SiteRoute } from '@rasm/portfolio/site/route';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { Effect, Layer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpServerResponse } from 'effect/http';
import { AtomRegistry } from 'effect/reactivity';
import { Router } from 'effect/ui';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/web-hosting', () => {
    it('response of a published page', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(
                yield* HtmlRenderer.layer(() => Effect.succeed('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><script src="/site/main.js" type="module"></script></head><body><div id="app"><!--app-html--></div></body></html>'), { budget: '1 minute' }).pipe(
                    Layer.merge(SecureRandom.layerWebCrypto),
                    Layer.build,
                ),
            );
            const { props } = SitePageCases.storedPlacements;
            const published = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
            const { entries } = published.published.portfolio;
            yield* Effect.promise(() =>
                Workload.measure(bench, [[entries.length, published]], (workload) => [
                    workload('HtmlRenderer.render entries', {
                        work: (page) =>
                            run(
                                HtmlRenderer.render(SitePage, page).pipe(
                                    Effect.provide(Layer.merge(AtomRegistry.layer, Router.static({ routes: SiteRoute, url: SiteRoute.print(page.route) }))),
                                    Effect.flatMap((response) => Effect.promise(() => HttpServerResponse.toWeb(response).text())),
                                    Effect.scoped,
                                ),
                            ),
                        verify: (html) => {
                            assert.deepStrictEqual(
                                entries.flatMap(({ title }) => (title === undefined || html.includes(`>${title}<`) ? [] : [title])),
                                [],
                            );
                            assert.notInclude(html, '<!--app-html-->');
                        },
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
