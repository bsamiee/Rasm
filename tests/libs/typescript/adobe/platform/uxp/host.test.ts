import process from 'node:process';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { ObjectModelError } from '@rasm/object-model/errors';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { UxpHost } from '@rasm/uxp/host';
import { Clock, Context, Effect, Function, Layer, Schema } from 'effect';
import { HttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('UxpHost', (suite) => {
    suite.effect(
        'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
        Effect.fnUntraced(function* () {
            vi.stubGlobal('require', fakeRequire({ indesign: { app: { version: '21.2' } } }));
            const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.String))]);
            assert.instanceOf(refused, ObjectModelError);
            assert.deepStrictEqual([loaded, refused.reason], [{ app: { version: '21.2' } }, { _tag: 'Refused' }]);
        }),
    );

    suite.effect(
        'calls a web service with the client of its layer',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            const { address } = yield* HttpRouter.serve(HttpRouter.add('GET', '/tones', HttpServerResponse.json({ tones: 3 })), { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build, Effect.map(Context.get(HttpServer.HttpServer)));
            assertTrue(NetAddress.isInetAddress(address), 'the web service listens on a loopback address');
            const answered = yield* HttpClient.get(`http://127.0.0.1:${address.port}/tones`).pipe(
                Effect.flatMap(({ json }) => json),
                Effect.provide(UxpHost.layer),
            );
            assert.deepStrictEqual(answered, { tones: 3 });
        }),
    );

    suite.effect(
        'reads nanoseconds where process.hrtime.bigint answers a number, as it does in UXP',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            vi.spyOn(process.hrtime, 'bigint').mockReturnValue(Function.cast<number, bigint>(5));
            const [wall, first, second] = yield* Effect.all([Clock.currentTimeNanos, Clock.monotonicTimeNanos, Effect.delay(Clock.monotonicTimeNanos, '2 millis')]).pipe(Effect.provide(UxpHost.layer));
            assert.isBelow(Math.abs(Number(wall / 1_000_000n) - (yield* Clock.currentTimeMillis)), 5000);
            assert.isTrue(second - first >= 1_000_000n);
        }),
    );
});
