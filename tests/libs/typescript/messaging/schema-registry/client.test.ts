import { RestError } from '@confluentinc/schemaregistry';
import { assert, expect, it } from '@effect/vitest';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { Duration, Effect, Redacted } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'registry call classifies a missing schema from the real in-memory client',
    Effect.fnUntraced(function* () {
        const { call } = yield* SchemaRegistry.make({ baseURLs: ['mock://'] }).pipe(
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('Mock registry made an HTTP request')),
            ),
        );
        const failure = yield* call('missing-value', (client) => client.getBySubjectAndId('missing-value', 123)).pipe(Effect.flip);
        assert.deepStrictEqual(failure.reason, { _tag: 'Rejected', status: 404, errorCode: 40_400 });
        assert.strictEqual(failure.subject, 'missing-value');
        assert.instanceOf(failure.cause, RestError);
    }),
);

it.live(
    'registry config and axios bridge transmit authenticated POST body and decode the supplied registry response via Effect HTTP',
    Effect.fnUntraced(function* () {
        const definition = { schema: '{"type":"string"}', schemaType: 'AVRO' };
        const fetcher = vi.fn<typeof fetch>(async (input, init) => {
            const request = new Request(input, init);
            assert.strictEqual(request.url, 'https://registry.invalid/subjects/river%2Fledger/versions?normalize=true');
            assert.strictEqual(request.method, 'POST');
            assert.strictEqual(request.headers.get('authorization'), 'Basic cmVhZGVyOnBhc3M=');
            assert.deepStrictEqual(await request.json(), definition);
            return Response.json({ id: 431 });
        });
        const { client, call } = yield* SchemaRegistry.make({
            baseURLs: ['https://registry.invalid'],
            basicAuthCredentials: { credentialsSource: 'USER_INFO', userInfo: Redacted.make('reader:pass') },
            cacheLatestTtl: Duration.seconds(13),
            retriesWait: Duration.millis(79),
            retriesMaxWait: Duration.millis(253),
            maxRetries: 0,
        }).pipe(Effect.provide(FetchHttpClient.layer), Effect.provideService(FetchHttpClient.Fetch, fetcher));
        assert.include(client.config(), { cacheLatestTtlSecs: 13, retriesWaitMs: 79, retriesMaxWaitMs: 253 });
        assert.strictEqual(yield* call('river/ledger', (opened) => opened.register('river/ledger', definition, true)), 431);

        expect(fetcher).toHaveBeenCalledOnce();
    }),
);
