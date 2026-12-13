import { isDeepStrictEqual } from 'node:util';
import { assert, layer } from '@effect/vitest';
import { firefox } from '@playwright/test';
import { Served } from '@rasm/testing/web/served';
import { Context, Effect, Layer, Schedule } from 'effect';
import { Rendering } from '#/rendering';
import { Published } from '#/served';

// --- [SERVICES] ------------------------------------------------------------------------

class Site extends Context.Service<Site>()('@rasm/e2e-portfolio/rendering.test/Site', {
    make: Effect.gen(function* () {
        const { origin } = yield* Published.serve;
        yield* Published.publish(origin, Rendering.content);
        return origin;
    }),
}) {}

class Session extends Context.Service<Session>()('@rasm/e2e-portfolio/rendering.test/Session', {
    make: Effect.acquireDisposable(Effect.promise(() => firefox.launch())),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.mergeAll(Layer.effect(Site, Site.make).pipe(Layer.provide(Served.platform)), Layer.effect(Session, Session.make)), { excludeTestServices: true })('portfolio in Firefox', (it) => {
    it.effect.each(Rendering.cases.filter(({ gecko }) => gecko))(
        '$viewer at $width: $shows',
        Effect.fnUntraced(function* (row: Rendering) {
            const [baseURL, browser] = yield* Effect.all([Site, Session]);
            const context = yield* Effect.acquireDisposable(Effect.promise(() => browser.newContext({ baseURL, ...(row.viewer === 'owner' && { extraHTTPHeaders: Published.OWNER }) })));
            const page = yield* Effect.promise(() => context.newPage());
            yield* Effect.promise(() => Rendering.visit(page, row));
            const seen = yield* Effect.promise(() => page.evaluate(row.read)).pipe(Effect.repeat({ until: (value) => isDeepStrictEqual(value, row.expected), schedule: Schedule.upTo(Schedule.spaced('50 millis'), { duration: '10 seconds' }) }));
            assert.deepStrictEqual(seen, row.expected);
        }),
    );
});
