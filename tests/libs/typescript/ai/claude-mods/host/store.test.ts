import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { Clock, Deferred, Effect, Fiber, Layer, Schema } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { HeadlessSession } from '#/headless-session';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLease = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Struct({ value: Schema.Struct({ expiresAtMs: Schema.Finite }) }) }));
const openTwo = Effect.gen(function* () {
    const first = yield* HeadlessSession.make({ plugin: 'sample-plugin' });
    yield* first.evaluate('Total.read');
    const second = yield* HeadlessSession.make({ plugin: 'sample-plugin', home: first.folder });
    return { first, second };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(nodeServices, layerTest), { excludeTestServices: true })('a store two running sessions share', (it) => {
    it.effect(
        'keeps every update of many writers in two sessions to one value at the same time',
        Effect.fnUntraced(function* () {
            const { first, second } = yield* openTwo;
            yield* Effect.all([first.evaluate('Total.count', 40), second.evaluate('Total.count', 40)], { concurrency: 'unbounded' });

            expect(yield* first.evaluate('Total.read')).toStrictEqual({ value: { _id: 'Option', _tag: 'Some', value: 80 } });
        }),
    );

    it.effect(
        'gives a lock to a second session only once the first released it, however long that holds it',
        Effect.fnUntraced(function* () {
            const [held, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const route = HttpRouter.add('GET', '/held', Deferred.succeed(held, undefined).pipe(Effect.andThen(Deferred.await(released)), Effect.as(HttpServerResponse.empty())));
            yield* Layer.build(HttpRouter.serve(route, { disableListenLog: true, disableLogger: true }));
            const url = yield* HttpServer.addressFormattedWith((address) => Effect.succeed(`${address}/held`));
            const { first, second } = yield* openTwo;
            const holding = yield* first.evaluate('Lease.hold', 'first', url).pipe(Effect.forkChild);
            yield* Deferred.await(held);
            const { value } = yield* Effect.flatMap(second.evaluate('Lease.read'), decodeLease);
            yield* Effect.flatMap(Clock.currentTimeMillis, (now) => Effect.sleep(value.value.expiresAtMs - now + 1));
            const refused = yield* second.evaluate('Lease.take', 'second', true);
            yield* Deferred.succeed(released, undefined);

            expect([refused, yield* Fiber.join(holding), yield* second.evaluate('Lease.hold', 'second', url)]).toStrictEqual([{ value: false }, { value: true }, { value: true }]);
        }),
    );
});
