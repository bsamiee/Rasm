import { Workload } from '@rasm/bench/workload';
import { Site } from '@rasm/portfolio/site/page';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { Effect, Layer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpServerResponse } from 'effect/http';
import { AtomRegistry } from 'effect/reactivity';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/web-hosting', () => {
    it('response of a published page', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(
                yield* HtmlRenderer.make(() => Effect.succeed('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><script src="/site/main.js" type="module"></script></head><body><div id="app"><!--app-html--></div></body></html>'), { budget: '1 minute' }).pipe(
                    Layer.effect(HtmlRenderer),
                    Layer.merge(SecureRandom.layerWebCrypto),
                    Layer.build,
                ),
            );
            const { props } = SiteCases.storedPlacements;
            const published = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
            const { entries } = published.published.portfolio;
            yield* Effect.promise(() =>
                Workload.measure(bench, [[entries.length, published]], (workload) => [
                    workload('HtmlRenderer.render entries', {
                        work: (page) =>
                            run(
                                HtmlRenderer.render(Site, page, { includeProps: true }).pipe(
                                    Effect.provide(AtomRegistry.layer),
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
