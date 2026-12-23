import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf } from '@effect/vitest/utils';
import { MessageSignature } from '@rasm/http/message/signature';
import { Egress } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Cause, Duration, Effect, Fiber, Function, Layer, Number, Option, Record, Redacted, Ref, Result, Schedule, Schema, SchemaIssue, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import { CircuitBreaker, RateLimiter } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { webHandlerClient } from '#/web-handler-client';

// --- [TYPES] ---------------------------------------------------------------------------

const TypedEvent = Schema.Struct({ type: Schema.Literals(['order.created', 'order.cancelled']), id: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();
const deliveryOutcome = <E>(result: Result.Result<HttpClientResponse.HttpClientResponse, E>) => Result.match(result, { onSuccess: ({ status }) => ['Delivered', status], onFailure: (error) => (HttpClientError.isHttpClientError(error) ? [error.reason._tag, error.response?.status] : error) });

// --- [FIXTURES] ------------------------------------------------------------------------

const url = new URL('https://hooks.test/sender');
const origin = 'events.sender.example';
const token = Redacted.make('ce-bearer-token');
const primarySecret = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
const secondarySecret = Redacted.make('whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD');
const ed25519Private = Redacted.make('whsk_nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A=');
const ed25519Public = Redacted.make('whpk_11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=');

const typedEndpoint = Endpoint.make({ protocol: Scheme.standard, payload: TypedEvent, eventType: Struct.get('type') });
const jsonEndpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json });
const asymmetricEndpoint = Endpoint.make({ protocol: Scheme.standardAsymmetric('endpoint-123'), payload: Schema.Json });

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DELIVERY]

it.effect.each([
    { status: 299, early: 1, attempts: 1, outcome: ['Delivered', 299], timestamps: ['0'] },
    { status: 300, early: 1, attempts: 1, outcome: ['StatusCodeError', 300], timestamps: ['0'] },
    { status: 429, early: 2, attempts: 3, outcome: ['StatusCodeError', 429], timestamps: ['0', '120', '240'] },
])(
    'sends a delivery answered $status $attempts times with fresh timestamps after its retry-after delays',
    Effect.fnUntraced(function* ({ status, early, attempts, outcome, timestamps }) {
        const [sender, receiver, seen] = yield* Effect.all([Sender.make({ endpoint: jsonEndpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint: jsonEndpoint, secrets: [primarySecret] }), Ref.make(Array.empty<string>())]);
        const app = Effect.gen(function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const delivery = yield* receiver.verify(incoming);
            assert.deepStrictEqual(delivery, { id: 'msg_retry', event: { test: 1 }, queryAuth: false });
            yield* Ref.update(seen, Array.append(Option.getOrElse(Headers.get(incoming.headers, 'webhook-timestamp'), Function.constant(''))));
            return HttpServerResponse.empty({ status, headers: { location: url.href, 'retry-after': '120' } });
        });
        const retry: Schedule.Schedule<number, HttpClientError.HttpClientError> = Schedule.recurs(2).pipe(Schedule.while(HttpClient.retryAfterAtMost('5 minutes')));
        const sending = yield* sender.deliver(url, { id: 'msg_retry', event: { test: 1 } }, { retry }).pipe(Effect.result, Effect.provide(webHandlerClient(app)), Effect.forkChild);
        yield* TestClock.adjust('239 seconds');
        const before = (yield* Ref.get(seen)).length;
        yield* TestClock.adjust('1 second');
        const recorded = yield* Ref.get(seen);
        assert.deepStrictEqual([deliveryOutcome(yield* Fiber.join(sending)), before, recorded.length, recorded], [outcome, early, attempts, timestamps]);
    }, Effect.provide(layer)),
);

it.effect(
    'builds a JSON POST that names its configured origin',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: jsonEndpoint, secrets: [primarySecret], egress: Egress.permissive, origin });
        const request = yield* sender.buildRequest(url, { id: 'msg_std', event: { test: 1 } });
        assert.strictEqual(request.method, 'POST');
        assert.include(request.headers, { 'content-type': 'application/json', 'webhook-id': 'msg_std', 'webhook-request-origin': origin });
        assert.strictEqual(yield* HttpServerRequest.fromClientRequest(request).text, '{"test":1}');
    }, Effect.provide(layer)),
);

it.effect(
    'serves RFC 9421 deliveries signed with the private key of a named key pair',
    Effect.fnUntraced(function* () {
        const { privateKey, publicKey } = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const endpoint = Endpoint.make({ protocol: MessageSignature.make({ algorithm: 'ed25519' }), payload: Schema.Json });
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [{ keyid: 'k1', key: privateKey }], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [{ keyid: 'k1', key: publicKey }] })]);
        const handler = yield* receiver.toWebHandler(({ event }) => Effect.succeed(HttpServerResponse.jsonUnsafe(event)));
        const response = yield* sender.buildRequest(url, { event: { signed: true } }).pipe(
            Effect.flatMap(HttpClientRequest.toWeb),
            Effect.flatMap((request) => Effect.promise(() => handler(request))),
        );
        assert.deepStrictEqual([response.status, yield* Effect.promise(() => response.json())], [200, { signed: true }]);
    }, Effect.provide(layer)),
);

it.effect(
    'refuses to sign with a verify-only public key',
    Effect.fnUntraced(function* () {
        const refusal = yield* Effect.flip(Sender.make({ endpoint: jsonEndpoint, secrets: [ed25519Public], egress: Egress.permissive }));
        assert.strictEqual(refusal._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);

it.effect(
    'broadcasts to the subscribers of an event type, each under its own secret, past one that fails',
    Effect.fnUntraced(function* () {
        const [sender, receivers, seen] = yield* Effect.all([
            Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.permissive }),
            Effect.all({ primary: Receiver.make({ endpoint: typedEndpoint, secrets: [primarySecret] }), secondary: Receiver.make({ endpoint: typedEndpoint, secrets: [secondarySecret] }) }),
            Ref.make(Array.empty<readonly [string, readonly string[]]>()),
        ]);
        const app = Effect.gen(function* () {
            const request = yield* HttpServerRequest.HttpServerRequest;
            const verified = yield* Effect.all(Record.map(receivers, (receiver) => Effect.isSuccess(receiver.verify(request))));
            yield* Ref.update(seen, Array.append([request.url, Record.keys(Record.filter(verified, Function.identity))] as const));
            return HttpServerResponse.empty({ status: request.url === '/broken' ? 500 : 204 });
        });
        const outcomes = yield* sender
            .broadcast(
                [
                    { id: 'sub-created', url: new URL('/created', url), eventTypes: ['order.created'] },
                    { id: 'sub-keyed', url: new URL('/keyed', url), eventTypes: ['order.created'], secrets: [secondarySecret] },
                    { id: 'sub-cancelled', url: new URL('/cancelled', url), eventTypes: ['order.cancelled'] },
                    { id: 'sub-broken', url: new URL('/broken', url) },
                ],
                { type: 'order.created', id: 'o4' },
                { concurrency: 1 },
            )
            .pipe(Effect.provide(webHandlerClient(app)));
        assert.deepStrictEqual(
            outcomes.map(({ subscriberId, outcome }) => [subscriberId, deliveryOutcome(outcome)]),
            [
                ['sub-created', ['Delivered', 204]],
                ['sub-keyed', ['Delivered', 204]],
                ['sub-broken', ['StatusCodeError', 500]],
            ],
        );
        assert.deepStrictEqual(yield* Ref.get(seen), [
            ['/created', ['primary']],
            ['/keyed', ['secondary']],
            ['/broken', ['primary']],
        ]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'a zero timeout', settings: { timeout: Duration.zero }, path: ['timeout'] },
    { label: 'the DNS root as origin', settings: { origin: '.' }, path: ['origin'] },
])(
    'refuses $label',
    Effect.fnUntraced(function* ({ settings, path }) {
        const failure = yield* Effect.flip(Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], ...settings }));
        assertInstanceOf(failure, Schema.SchemaError);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map((issue) => issue.path),
            [path],
        );
    }, Effect.provide(layer)),
);

it.effect(
    'refuses to broadcast with no concurrency',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.permissive });
        const failure = yield* sender.broadcast([{ id: 'sub-any', url }], { type: 'order.created', id: 'o1' }, { concurrency: 0 }).pipe(Effect.provide(webHandlerClient(Effect.die('refused broadcast reached transport'))), Effect.flip);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['concurrency']],
        );
    }, Effect.provide(layer)),
);

// --- [TRANSPORT]

it.effect(
    'rejects a destination outside the configured egress policy before transport',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret] });
        const client = webHandlerClient(Effect.die('refused destination must not reach transport'));
        const error = yield* sender.deliver(Url.setProtocol(url, 'http:'), { event: { type: 'order.created', id: 'o1' } }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(error) ? error.reason._tag : error._tag, 'InvalidUrlError');
    }, Effect.provide(layer)),
);

it.effect(
    'opens a circuit after one failed delivery and allows a probe when its open interval ends',
    Effect.fnUntraced(
        function* () {
            const breaker = yield* CircuitBreaker.make({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '30 seconds' });
            const calls = yield* Ref.make(0);
            const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.permissive, circuitBreaker: breaker });
            const failed = calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ status: 503 })), webHandlerClient);
            const accepted = calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ status: 204 })), webHandlerClient);
            const delivery = { event: { type: 'order.created', id: 'order' } } as const;
            const first = yield* sender.deliver(url, delivery).pipe(Effect.provide(failed), Effect.flip);
            assert.deepStrictEqual(HttpClientError.isHttpClientError(first) ? [first.reason._tag, first.response?.status] : [first._tag], ['StatusCodeError', 503]);
            yield* TestClock.adjust('29999 millis');
            const opened = yield* sender.deliver(url, delivery).pipe(Effect.provide(accepted), Effect.flip);
            assert.strictEqual(opened._tag, 'CircuitBreakerError');
            assert.strictEqual(yield* Ref.get(calls), 1);
            yield* TestClock.adjust('1 millis');
            assert.strictEqual((yield* sender.deliver(url, delivery).pipe(Effect.provide(accepted))).status, 204);
            assert.strictEqual(yield* Ref.get(calls), 2);
        },
        Effect.provide([layer, CircuitBreaker.layerStoreMemory()]),
    ),
);

it.effect(
    'uses manual redirect handling and reports a 302 instead of succeeding',
    Effect.fnUntraced(function* () {
        const seen = yield* Ref.make<readonly globalThis.RequestInit['redirect'][]>([]);
        const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
        const client = Layer.provide(
            FetchHttpClient.layer,
            Layer.succeed(FetchHttpClient.Fetch, (_input, init) => Ref.update(seen, Array.append(init?.redirect)).pipe(Effect.as(new Response(null, { status: 302, headers: { location: new URL('/redirected', url).href } })), runPromise)),
        );
        const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.permissive });
        const refusal = yield* sender.deliver(url, { event: { type: 'order.created', id: 'o-redir' } }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(refusal) ? [refusal.reason._tag, refusal.response?.status] : [refusal._tag], ['StatusCodeError', 302]);
        assert.deepStrictEqual(yield* Ref.get(seen), ['manual']);
    }, Effect.provide(layer)),
);

it.effect(
    'times out a transport that has not replied by its deadline',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.permissive, timeout: Duration.millis(50) });
        const pending = yield* sender.deliver(url, { event: { type: 'order.created', id: 'o-slow' } }).pipe(Effect.provide(Effect.never.pipe(Effect.interruptible, webHandlerClient)), Effect.flip, Effect.forkChild);
        yield* TestClock.adjust('50 millis');
        const refusal = yield* Fiber.join(pending);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(refusal) ? [refusal.reason._tag, Cause.isTimeoutError(refusal.reason.cause)] : [refusal._tag], ['TransportError', true]);
    }, Effect.provide(layer)),
);

it.effect(
    'paces successful deliveries sharing an origin at the configured rate',
    Effect.fnUntraced(
        function* () {
            const limiter = yield* RateLimiter.RateLimiter;
            const calls = yield* Ref.make(0);
            const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.permissive, rateLimiter: { limiter, limit: 1, window: '1 second', times: 0 } });
            const client = yield* calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ status: 204 })), webHandlerClient, Layer.build);
            const deliver = (target: URL, id: string) => sender.deliver(target, { event: { type: 'order.created', id } }).pipe(Effect.provide(client));
            assert.strictEqual((yield* deliver(url, 'first')).status, 204);
            const second = yield* deliver(new URL('/another', url), 'second').pipe(Effect.forkChild);
            const independent = yield* deliver(Url.setHostname(url, 'other.test'), 'independent').pipe(Effect.forkChild);
            yield* TestClock.adjust('999 millis');
            assert.strictEqual(yield* Ref.get(calls), 2);
            assert.strictEqual((yield* Fiber.join(independent)).status, 204);
            yield* TestClock.adjust('1 millis');
            assert.strictEqual((yield* Fiber.join(second)).status, 204);
            assert.strictEqual(yield* Ref.get(calls), 3);
        },
        Effect.provide([layer, RateLimiter.layer.pipe(Layer.provide(RateLimiter.layerStoreMemory))]),
    ),
);

it.effect(
    'checks every redirect destination against the configured egress policy',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: typedEndpoint, secrets: [primarySecret], egress: Egress.make({ redirects: 1 }) });
        const calls = yield* Ref.make(Array.empty<string>());
        const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
        const client = Layer.provide(
            FetchHttpClient.layer,
            Layer.succeed(FetchHttpClient.Fetch, (input) => Ref.update(calls, Array.append(new Request(input).url)).pipe(Effect.as(new Response(null, { status: 307, headers: { location: Url.setProtocol(new URL('/second', url), 'http:').href } })), runPromise)),
        );
        const error = yield* sender.deliver(url, { event: { type: 'order.created', id: 'r1' } }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(error) ? error.reason._tag : error._tag, 'InvalidUrlError');
        assert.deepStrictEqual(yield* Ref.get(calls), [url.href]);
    }, Effect.provide(layer)),
);

it.effect(
    're-signs an allowed redirect for its new RFC 9421 target URI',
    Effect.fnUntraced(function* () {
        const rfcEndpoint = Endpoint.make({ protocol: MessageSignature.make({ algorithm: 'hmac-sha256' }), payload: Schema.Json });
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: rfcEndpoint, secrets: [primarySecret], egress: Egress.make({ redirects: 1 }) }), Receiver.make({ endpoint: rfcEndpoint, secrets: [primarySecret] })]);
        const seen = yield* Ref.make(Array.empty<{ readonly target: string; readonly event: typeof rfcEndpoint.payload.Type }>());
        const first = new URL('/first', url);
        const second = new URL('/second', url);
        const client = webHandlerClient(
            HttpServerRequest.HttpServerRequest.pipe(
                Effect.flatMap((request) =>
                    receiver.verify(request).pipe(
                        Effect.tap(({ event }) => Ref.update(seen, Array.append({ target: request.url, event }))),
                        Effect.as(request.url === first.pathname ? HttpServerResponse.empty({ status: 307, headers: { location: second.href } }) : HttpServerResponse.empty({ status: 204 })),
                    ),
                ),
            ),
        );
        const event = { order: 'r2' };
        const response = yield* sender.deliver(first, { event }).pipe(Effect.provide(client));
        assert.strictEqual(response.status, 204);
        assert.deepStrictEqual(
            yield* Ref.get(seen),
            [first, second].map(({ pathname }) => ({ target: pathname, event })),
        );
    }, Effect.provide(layer)),
);

// --- [PREFLIGHT]

it.effect.each([
    { rate: 60, granted: Option.some(60) },
    { rate: 200, granted: Option.some(120) },
])(
    'grants a requested rate of $rate only up to the configured ceiling',
    Effect.fnUntraced(function* ({ rate, granted }) {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive, origin });
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin], allowedRate: 120 } });
        const answer = yield* sender.preflight(url, { rate }).pipe(Effect.provide(webHandlerClient(receiver.receive(() => Effect.die('preflight must not dispatch')))));
        assert.deepStrictEqual(answer, { allowedOrigin: origin, allowedRate: granted, allow: Option.some(['POST', 'OPTIONS'] as const) });
    }, Effect.provide(layer)),
);

it.effect(
    'asks for its origin, rate and callback and reads a wildcard answer as unlimited',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive, origin });
        const asked = yield* Ref.make(Array.empty<{ readonly method: string; readonly url: string; readonly body: string; readonly headers: Headers.Headers }>());
        const app = HttpServerRequest.HttpServerRequest.pipe(
            Effect.flatMap(({ method, url: path, text, headers }) => Effect.flatMap(text, (body) => Ref.update(asked, Array.append({ method, url: path, body, headers })))),
            Effect.as(HttpServerResponse.empty({ status: 200, headers: { allow: 'POST', 'webhook-allowed-origin': '*', 'webhook-allowed-rate': '*' } })),
        );
        const answer = yield* sender.preflight(url, { rate: 60, callback: 'https://callbacks.example/confirm' }).pipe(Effect.provide(webHandlerClient(app)));
        assert.deepStrictEqual(answer, { allowedOrigin: '*', allowedRate: Option.none(), allow: Option.some(['POST'] as const) });
        const [request] = yield* Ref.get(asked);
        assertDefined(request);
        assert.deepStrictEqual([request.method, request.url, request.body], ['OPTIONS', '/sender', '']);
        assert.include(request.headers, { 'webhook-request-origin': origin, 'webhook-request-rate': '60', 'webhook-request-callback': 'https://callbacks.example/confirm' });
    }, Effect.provide(layer)),
);

it.effect.each([
    { headers: { allow: 'GET', 'webhook-allowed-origin': origin, 'webhook-allowed-rate': '60' }, reason: 'DisallowedMethod' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': 'unlisted.example', 'webhook-allowed-rate': '60' }, reason: 'DisallowedOrigin' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': origin }, reason: 'DisallowedRate' },
])(
    'refuses an unsuccessful preflight agreement with $reason',
    Effect.fnUntraced(function* ({ headers, reason }) {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive, origin });
        const client = HttpServerResponse.empty({ status: 200, headers }).pipe(Effect.succeed, webHandlerClient);
        const error = yield* sender.preflight(url, { rate: 60 }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(error._tag === 'WebhookError' ? [error._tag, error.reason._tag] : [error._tag], ['WebhookError', reason]);
    }, Effect.provide(layer)),
);

it.effect(
    'requires an origin before sending a preflight request',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive });
        const error = yield* sender.preflight(url).pipe(Effect.provide(webHandlerClient(Effect.die('preflight missing origin must not reach transport'))), Effect.flip);
        assert.strictEqual(error._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);

// --- [CHALLENGES]

it.effect.each([
    { version: 'WEV-v1', pair: Effect.all([Sender.make({ endpoint: jsonEndpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint: jsonEndpoint, secrets: [primarySecret] })]) },
    { version: 'WEV-v2a', pair: Effect.all([Sender.make({ endpoint: asymmetricEndpoint, secrets: [ed25519Private], egress: Egress.permissive }), Receiver.make({ endpoint: asymmetricEndpoint, secrets: [ed25519Public] })]) },
])(
    'completes the $version HTTP challenge without dispatching a delivery',
    Effect.fnUntraced(function* ({ pair }) {
        const [sender, receiver] = yield* pair;
        const client = webHandlerClient(receiver.receive(() => Effect.die('challenge must not reach delivery handler')));
        yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client));
    }, Effect.provide(layer)),
);

it.effect(
    'rejects an invalid endpoint challenge response',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: jsonEndpoint, secrets: [primarySecret], egress: Egress.permissive });
        const client = HttpServerResponse.empty({ status: 204, headers: { 'webhook-challenge-response': 'v1,invalid' } }).pipe(Effect.succeed, webHandlerClient);
        const error = yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(error._tag === 'HttpSecurityError' ? [error._tag, error.reason._tag] : [error._tag], ['HttpSecurityError', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'refuses to challenge an endpoint whose scheme defines no challenge',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: Endpoint.make({ protocol: Scheme.github, payload: Schema.Json }), secrets: [Redacted.make('gh-secret')], egress: Egress.permissive });
        const failure = yield* sender.verifyEndpoint(url).pipe(Effect.provide(webHandlerClient(Effect.die('refused challenge reached transport'))), Effect.flip);
        assert.strictEqual(failure._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);

it.effect(
    'refuses an empty challenge',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: jsonEndpoint, secrets: [primarySecret], egress: Egress.permissive });
        const failure = yield* sender.verifyEndpoint(url, { challenge: '' }).pipe(Effect.provide(webHandlerClient(Effect.die('refused challenge reached transport'))), Effect.flip);
        assertInstanceOf(failure, Schema.SchemaError);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['challenge']],
        );
    }, Effect.provide(layer)),
);
