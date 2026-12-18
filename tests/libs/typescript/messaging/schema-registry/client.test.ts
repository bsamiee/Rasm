import { assert, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import { Array, Cause, Effect, Layer, Option, Redacted, Ref, Schema } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpRouter, type HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const definition = { schema: '{"type":"string"}', schemaType: 'AVRO' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const connect = Effect.fnUntraced(function* (routes: Layer.Layer<never, never, HttpRouter.HttpRouter>) {
    const served = yield* Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(routes, { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );
    const routed = Layer.succeed(FetchHttpClient.Fetch, (input, init) => served.handler(new Request(input, init)));
    return yield* SchemaRegistry.make({ baseURLs: ['https://registry.invalid'], basicAuthCredentials: { credentialsSource: 'USER_INFO', userInfo: Redacted.make('reader:pass') }, maxRetries: 0 }).pipe(Effect.provide(Layer.provide(FetchHttpClient.layer, routed)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'sends the Confluent client requests through HttpClient with their credentials and bodies',
    Effect.fnUntraced(function* () {
        const recorded = yield* Ref.make<readonly { readonly method: string; readonly url: string; readonly authorization: Option.Option<string>; readonly body: string }[]>([]);
        const answer = (reply: unknown) =>
            Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest) {
                const body = yield* Effect.orDie(request.text);
                yield* Ref.update(recorded, Array.append({ method: request.method, url: request.url, authorization: Headers.get(request.headers, 'authorization'), body }));
                return HttpServerResponse.jsonUnsafe(reply);
            });
        const { call } = yield* connect(HttpRouter.addAll([HttpRouter.route('POST', '/subjects/:subject/versions', answer({ id: 431 })), HttpRouter.route('GET', '/schemas/ids/:id', answer({ schema: definition.schema }))]));
        assert.strictEqual(yield* call('river/ledger', (client) => client.register('river/ledger', definition, true)), 431);
        assert.strictEqual((yield* call('river/ledger', (client) => client.getBySubjectAndId('river/ledger', 431))).schema, definition.schema);
        const [registration, lookup] = yield* Ref.get(recorded);
        assertDefined(registration);
        assert.deepStrictEqual({ ...registration, body: yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Json))(registration.body) }, { method: 'POST', url: '/subjects/river%2Fledger/versions?normalize=true', authorization: Option.some('Basic cmVhZGVyOnBhc3M='), body: definition });
        assert.deepStrictEqual(lookup, { method: 'GET', url: '/schemas/ids/431?subject=river%2Fledger', authorization: Option.some('Basic cmVhZGVyOnBhc3M='), body: '' });
    }),
);

it.live.each([
    { status: 422, errorCode: 42_201, reason: { _tag: 'Rejected', status: 422, errorCode: 42_201 } },
    { status: 503, errorCode: 50_001, reason: { _tag: 'Unavailable', status: 503 } },
] as const)(
    'reads a $status registry answer as $reason',
    Effect.fnUntraced(function* ({ status, errorCode, reason }) {
        const { call } = yield* connect(HttpRouter.add('POST', '/subjects/orders-value/versions', HttpServerResponse.jsonUnsafe({ error_code: errorCode, message: 'refused' }, { status })));
        const failure = yield* call('orders-value', (client) => client.register('orders-value', definition, false)).pipe(Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.subject], [reason, 'orders-value']);
    }),
);

it.live(
    'reports a transport timeout as Unavailable without a status',
    Effect.fnUntraced(function* () {
        const failing = HttpClient.make((request) => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause: new Cause.TimeoutError() }) })));
        const { call } = yield* SchemaRegistry.make({ baseURLs: ['https://registry.invalid'], maxRetries: 0 }).pipe(Effect.provideService(HttpClient.HttpClient, failing));
        const failure = yield* call('orders-value', (client) => client.getAllVersions('orders-value')).pipe(Effect.flip);
        assertInstanceOf(failure, SchemaRegistryError);
        assert.deepStrictEqual(failure.reason, { _tag: 'Unavailable' });
        assert.strictEqual(failure.subject, 'orders-value');
    }),
);

it.effect(
    'refuses a fractional cache capacity as Configuration naming the registry',
    Effect.fnUntraced(function* () {
        const failure = yield* SchemaRegistry.make({ baseURLs: ['https://registry.invalid'], cacheCapacity: 1.5 }).pipe(
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('invalid config must not make HTTP requests')),
            ),
            Effect.flip,
        );
        assertInstanceOf(failure, SchemaRegistryError);
        assert.deepStrictEqual(failure.reason, { _tag: 'Configuration' });
        assert.strictEqual(failure.subject, 'https://registry.invalid');
        assertInstanceOf(failure.cause, Schema.SchemaError);
    }),
);
