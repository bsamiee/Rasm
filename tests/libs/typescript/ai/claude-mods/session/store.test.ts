import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { Clock, Context, Deferred, Effect, Fiber, Layer, Schema } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { PluginSession } from '#/plugin-session';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLease = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Struct({ value: Schema.Struct({ expiresAtMs: Schema.Finite }) }) }));

// --- [FIXTURES] ------------------------------------------------------------------------

class Neighbors extends Context.Service<Neighbors>()('@rasm/test-claude-mods/session/store.test/Neighbors', {
    make: Effect.gen(function* () {
        const first = yield* PluginSession.make({ plugin: 'sample-plugin' });
        yield* first.evaluate('Total.read');
        const second = yield* PluginSession.make({ plugin: 'sample-plugin', home: first.folder });
        return { first, second };
    }),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Neighbors, Neighbors.make).pipe(Layer.provideMerge(Layer.merge(nodeServices, layerTest))), { excludeTestServices: true })('a store two running sessions share', (it) => {
    it.effect(
        'keeps every update of many writers in two sessions to one value at the same time',
        Effect.fnUntraced(function* () {
            const { first, second } = yield* Neighbors;
            yield* Effect.all([first.evaluate('Total.count', 40), second.evaluate('Total.count', 40)], { concurrency: 'unbounded' });

            expect(yield* first.evaluate('Total.read')).toStrictEqual({ value: { _id: 'Option', _tag: 'Some', value: 80 } });
        }),
    );

    it.effect(
        'gives a lock to a second session only once the first released it, however long that holds it',
        Effect.fnUntraced(function* () {
            const { first, second } = yield* Neighbors;
            const [isHeld, isReleased] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const route = HttpRouter.add('GET', '/held', Deferred.succeed(isHeld, undefined).pipe(Effect.andThen(Deferred.await(isReleased)), Effect.as(HttpServerResponse.empty())));
            yield* Layer.build(HttpRouter.serve(route, { disableListenLog: true, disableLogger: true }));
            const url = yield* HttpServer.addressFormattedWith((address) => Effect.succeed(`${address}/held`));
            const firstHold = yield* first.evaluate('Lease.hold', 'first', url).pipe(Effect.forkChild);
            yield* Deferred.await(isHeld);
            const { value } = yield* Effect.flatMap(second.evaluate('Lease.read'), decodeLease);
            yield* Effect.flatMap(Clock.currentTimeMillis, (now) => Effect.sleep(value.value.expiresAtMs - now + 1));
            const early = yield* second.evaluate('Lease.take', 'second', true);
            yield* Deferred.succeed(isReleased, undefined);

            expect([early, yield* Fiber.join(firstHold), yield* second.evaluate('Lease.hold', 'second', url)]).toStrictEqual([{ value: false }, { value: true }, { value: true }]);
        }),
    );
});
