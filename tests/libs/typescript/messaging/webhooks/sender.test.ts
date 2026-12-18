import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { MessageSignature } from '@rasm/http/message/signature';
import { Egress } from '@rasm/http/policy/egress';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Cause, Duration, Effect, Fiber, Function, Layer, Number, Option, Redacted, Ref, Result, Schedule } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { CircuitBreaker, RateLimiter } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport, endpoint } = DeliveryFixture;
const origin = 'events.sender.example';
const token = Redacted.make('ce-bearer-token');

// --- [OPERATIONS] ----------------------------------------------------------------------

const deliveryOutcome = <E>(result: Result.Result<HttpClientResponse.HttpClientResponse, E>) => Result.match(result, { onSuccess: ({ status }) => ['Delivered', status], onFailure: (error) => (HttpClientError.isHttpClientError(error) ? [error.reason._tag, error.response?.status] : error) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { status: 299, early: 1, attempts: 1, outcome: ['Delivered', 299], timestamps: ['0'] },
    { status: 300, early: 1, attempts: 1, outcome: ['StatusCodeError', 300], timestamps: ['0'] },
    { status: 429, early: 2, attempts: 3, outcome: ['StatusCodeError', 429], timestamps: ['0', '120', '240'] },
])(
    'sends a delivery answered $status $attempts times with fresh timestamps after its retry-after delays',
    Effect.fnUntraced(function* ({ status, early, attempts, outcome, timestamps }) {
        const [{ sender, receiver }, seen] = yield* Effect.all([Fixture.makePair(Scheme.standard, Fixture.vectors.standard.secret), Ref.make(Array.empty<string>())]);
        const app = Effect.gen(function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const delivery = yield* receiver.verify(incoming);
            assert.deepStrictEqual(delivery, { id: Fixture.vectors.standard.id, event: { test: 1 }, queryAuth: false });
            yield* Ref.update(seen, Array.append(Option.getOrElse(Headers.get(incoming.headers, 'webhook-timestamp'), Function.constant(''))));
            return HttpServerResponse.empty({ status, headers: { location: url, 'retry-after': '120' } });
        });
        const retry: Schedule.Schedule<number, HttpClientError.HttpClientError> = Schedule.recurs(2).pipe(Schedule.while(HttpClient.retryAfterAtMost('5 minutes')));
        const sending = yield* sender.deliver(url, { id: Fixture.vectors.standard.id, event: { test: 1 } }, { retry }).pipe(Effect.result, Effect.provide(transport(app)), Effect.forkChild);
        yield* TestClock.adjust('239 seconds');
        const before = (yield* Ref.get(seen)).length;
        yield* TestClock.adjust('1 second');
        const recorded = yield* Ref.get(seen);
        assert.deepStrictEqual([deliveryOutcome(yield* Fiber.join(sending)), before, recorded.length, recorded], [outcome, early, attempts, timestamps]);
    }, Effect.provide(layer)),
);

it.effect(
    'builds a signed JSON POST request and verifies over toWebHandler for both Standard Webhooks and RFC 9421',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* Fixture.makePair(Scheme.standard, Fixture.vectors.standard.secret);
        const built = yield* sender.buildRequest(url, { id: Fixture.vectors.standard.id, event: { test: 1 } });
        assert.strictEqual(built.method, 'POST');
        assert.strictEqual(Option.getOrUndefined(Headers.get(built.headers, 'content-type')), 'application/json');
        const webHandler = yield* receiver.toWebHandler(({ id, event }) => Effect.succeed(HttpServerResponse.jsonUnsafe({ ok: true, id, event })));
        const response = yield* HttpClientRequest.toWeb(built).pipe(Effect.flatMap((request) => Effect.promise(() => webHandler(request))));
        assert.strictEqual(response.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { ok: true, id: Fixture.vectors.standard.id, event: { test: 1 } });
        const sigService = yield* Signature.Signature;
        const kp = yield* sigService.generateKeyPair(Signature.ed25519);
        const rfcEndpoint = Fixture.makeEndpoint(MessageSignature.make({ algorithm: 'ed25519' }));
        const [rfcSender, rfcReceiver] = yield* Effect.all([Sender.make({ endpoint: rfcEndpoint, secrets: [{ keyid: 'k1', key: kp.privateKey }], egress: Egress.permissive }), Receiver.make({ endpoint: rfcEndpoint, secrets: [{ keyid: 'k1', key: kp.publicKey }] })]);
        const rfcReq = yield* rfcSender.buildRequest(url, { id: 'rfc_1', event: { signed: true } });
        const rfcHandler = yield* rfcReceiver.toWebHandler(({ event }) => Effect.succeed(HttpServerResponse.jsonUnsafe(event)));
        const rfcRes = yield* HttpClientRequest.toWeb(rfcReq).pipe(Effect.flatMap((request) => Effect.promise(() => rfcHandler(request))));
        assert.strictEqual(rfcRes.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => rfcRes.json()), { signed: true });
    }, Effect.provide(layer)),
);

it.effect(
    'broadcasts events with eventTypes filtering, failure isolation, and per-subscriber secrets',
    Effect.fnUntraced(function* () {
        const [fanoutSender, defaultReceiver, customReceiver, seen] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive }),
            Receiver.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)] }),
            Receiver.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.foreign)] }),
            Ref.make(Array.empty<string>()),
        ]);
        const fanoutApp = HttpServerRequest.HttpServerRequest.pipe(
            Effect.flatMap((req) =>
                req.url.includes('/fail')
                    ? Effect.succeed(HttpServerResponse.empty({ status: 500 }))
                    : Effect.all([Fixture.outcome((req.url.includes('/custom') ? customReceiver : defaultReceiver).verify(req)), Fixture.outcome((req.url.includes('/custom') ? defaultReceiver : customReceiver).verify(req))]).pipe(
                          Effect.tap(([primary, secondary]) => Effect.sync(() => assert.deepStrictEqual([primary, secondary], ['verified', 'Mismatch']))),
                          Effect.andThen(Ref.update(seen, Array.append(req.url))),
                          Effect.as(HttpServerResponse.empty()),
                      ),
            ),
        );
        const outcomes = yield* fanoutSender
            .broadcast(
                [
                    { id: 'sub-created', url: 'https://hooks.test/ok', eventTypes: ['order.created'] },
                    { id: 'sub-custom', url: 'https://hooks.test/custom', eventTypes: ['order.created'], secrets: [Redacted.make(Fixture.vectors.standard.foreign)] },
                    { id: 'sub-cancelled', url: 'https://hooks.test/skip', eventTypes: ['order.cancelled'] },
                    { id: 'sub-broken', url: 'https://hooks.test/fail' },
                ],
                { type: 'order.created', id: 'o4' },
                { concurrency: 2 },
            )
            .pipe(Effect.provide(transport(fanoutApp)));
        assert.deepStrictEqual(
            outcomes.map(({ subscriberId, outcome }) => [subscriberId, deliveryOutcome(outcome)]),
            [
                ['sub-created', ['Delivered', 204]],
                ['sub-custom', ['Delivered', 204]],
                ['sub-broken', ['StatusCodeError', 500]],
            ],
        );
        assert.deepStrictEqual((yield* Ref.get(seen)).toSorted(), ['/custom', '/ok']);
    }, Effect.provide(layer)),
);

it.effect(
    'rejects a destination outside the configured egress policy before transport',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)] });
        const client = transport(Effect.die('refused destination must not reach transport'));
        const error = yield* sender.deliver('http://hooks.test/sender', { event: { type: 'order.created', id: 'o1' } }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(error) ? error.reason._tag : error._tag, 'InvalidUrlError');
    }, Effect.provide(layer)),
);

it.effect(
    'opens a circuit after one failed delivery and allows a probe when its open interval ends',
    Effect.fnUntraced(
        function* () {
            const breaker = yield* CircuitBreaker.make({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '30 seconds' });
            const calls = yield* Ref.make(0);
            const sender = yield* Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive, circuitBreaker: breaker });
            const failed = transport(Ref.update(calls, Number.increment).pipe(Effect.as(HttpServerResponse.empty({ status: 503 }))));
            const accepted = transport(Ref.update(calls, Number.increment).pipe(Effect.as(HttpServerResponse.empty({ status: 204 }))));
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
            Layer.succeed(FetchHttpClient.Fetch, (_input, init) => Ref.update(seen, Array.append(init?.redirect)).pipe(Effect.as(new Response(null, { status: 302, headers: { location: 'https://hooks.test/redirected' } })), runPromise)),
        );
        const sender = yield* Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive });
        const refusal = yield* sender.deliver(url, { event: { type: 'order.created', id: 'o-redir' } }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(refusal) ? [refusal.reason._tag, refusal.response?.status] : [refusal._tag], ['StatusCodeError', 302]);
        assert.deepStrictEqual(yield* Ref.get(seen), ['manual']);
    }, Effect.provide(layer)),
);

it.effect(
    'times out a transport that has not replied by its deadline',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive, timeout: Duration.millis(50) });
        const pending = yield* sender.deliver(url, { event: { type: 'order.created', id: 'o-slow' } }).pipe(Effect.provide(transport(Effect.interruptible(Effect.never))), Effect.flip, Effect.forkChild);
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
            const sender = yield* Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive, rateLimiter: { limiter, limit: 1, window: '1 second', times: 0 } });
            const client = yield* calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ status: 204 })), transport, Layer.build);
            const deliver = (target: string, id: string) => sender.deliver(target, { event: { type: 'order.created', id } }).pipe(Effect.provide(client));
            assert.strictEqual((yield* deliver(url, 'first')).status, 204);
            const second = yield* deliver(new URL('/another', url).href, 'second').pipe(Effect.forkChild);
            const independent = yield* deliver('https://other.test/sender', 'independent').pipe(Effect.forkChild);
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
        const sender = yield* Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.make({ redirects: 1 }) });
        const calls = yield* Ref.make(Array.empty<string>());
        const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
        const client = Layer.provide(
            FetchHttpClient.layer,
            Layer.succeed(FetchHttpClient.Fetch, (input) => Ref.update(calls, Array.append(new Request(input).url)).pipe(Effect.as(new Response(null, { status: 307, headers: { location: 'http://hooks.test/second' } })), runPromise)),
        );
        const error = yield* sender.deliver(url, { event: { type: 'order.created', id: 'r1' } }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(HttpClientError.isHttpClientError(error) ? error.reason._tag : error._tag, 'InvalidUrlError');
        assert.deepStrictEqual(yield* Ref.get(calls), [url]);
    }, Effect.provide(layer)),
);

it.effect(
    're-signs an allowed redirect for its new RFC 9421 target URI',
    Effect.fnUntraced(function* () {
        const rfcEndpoint = Fixture.makeEndpoint(MessageSignature.make({ algorithm: 'hmac-sha256' }));
        const secret = Redacted.make(Fixture.vectors.standard.secret);
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: rfcEndpoint, secrets: [secret], egress: Egress.make({ redirects: 1 }) }), Receiver.make({ endpoint: rfcEndpoint, secrets: [secret] })]);
        const seen = yield* Ref.make(Array.empty<{ readonly target: string; readonly event: typeof rfcEndpoint.payload.Type }>());
        const client = transport(
            HttpServerRequest.HttpServerRequest.pipe(
                Effect.flatMap((request) =>
                    receiver.verify(request).pipe(
                        Effect.tap(({ event }) => Ref.update(seen, Array.append({ target: request.url, event }))),
                        Effect.as(request.url.endsWith('/first') ? HttpServerResponse.empty({ status: 307, headers: { location: 'https://hooks.test/second' } }) : HttpServerResponse.empty({ status: 204 })),
                    ),
                ),
            ),
        );
        const event = { order: 'r2' };
        const response = yield* sender.deliver('https://hooks.test/first', { event }).pipe(Effect.provide(client));
        assert.strictEqual(response.status, 204);
        assert.deepStrictEqual(yield* Ref.get(seen), [
            { target: '/first', event },
            { target: '/second', event },
        ]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { rate: 60, granted: Option.some(60) },
    { rate: 200, granted: Option.some(120) },
])(
    'grants a requested rate of $rate only up to the configured ceiling',
    Effect.fnUntraced(function* ({ rate, granted }) {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive, origin });
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin], allowedRate: 120 } });
        const answer = yield* sender.preflight(url, { rate }).pipe(Effect.provide(transport(receiver.receive(() => Effect.die('preflight must not dispatch')))));
        assert.deepStrictEqual(answer, { allowedOrigin: origin, allowedRate: granted, allow: Option.some(['POST', 'OPTIONS'] as const) });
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
        const client = transport(Effect.succeed(HttpServerResponse.empty({ status: 200, headers })));
        const error = yield* sender.preflight(url, { rate: 60 }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(error._tag === 'WebhookError' ? [error._tag, error.reason._tag] : [error._tag], ['WebhookError', reason]);
    }, Effect.provide(layer)),
);

it.effect(
    'requires an origin before sending a preflight request',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive });
        const error = yield* sender.preflight(url).pipe(Effect.provide(transport(Effect.die('preflight missing origin must not reach transport'))), Effect.flip);
        assert.strictEqual(error._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);

it.effect(
    'completes the WEV-v1 HTTP challenge without dispatching a delivery',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* Fixture.makePair(Scheme.standard, Fixture.vectors.standard.secret);
        const client = transport(receiver.receive(() => Effect.die('challenge must not reach delivery handler')));
        yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client));
    }, Effect.provide(layer)),
);

it.effect(
    'completes the WEV-v2a HTTP challenge with a verify-only public key',
    Effect.fnUntraced(function* () {
        const scheme = Scheme.standardAsymmetric('endpoint-123');
        const [sender, receiver] = yield* Effect.all([Fixture.makeSender(scheme, Fixture.vectors.ed25519.secret), Fixture.makeReceiver(scheme, Fixture.vectors.ed25519.public)]);
        const client = transport(receiver.receive(() => Effect.die('challenge must not reach delivery handler')));
        yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client));
    }, Effect.provide(layer)),
);

it.effect(
    'rejects an invalid endpoint challenge response',
    Effect.fnUntraced(function* () {
        const sender = yield* Fixture.makeSender(Scheme.standard, Fixture.vectors.standard.secret);
        const client = transport(Effect.succeed(HttpServerResponse.empty({ status: 204, headers: { 'webhook-challenge-response': 'v1,invalid' } })));
        const error = yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(error._tag === 'HttpSecurityError' ? [error._tag, error.reason._tag] : [error._tag], ['HttpSecurityError', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'rejects unsupported challenge schemes and empty challenges without a transport call',
    Effect.fnUntraced(function* () {
        const [github, standard] = yield* Effect.all([Fixture.makeSender(Scheme.github, 'gh-secret'), Fixture.makeSender(Scheme.standard, Fixture.vectors.standard.secret)]);
        const client = transport(Effect.die('invalid challenge must not reach transport'));
        const failures = yield* Effect.all([Effect.flip(github.verifyEndpoint(url)), Effect.flip(standard.verifyEndpoint(url, { challenge: '' }))]).pipe(Effect.provide(client));
        assert.deepStrictEqual(
            failures.map(({ _tag }) => _tag),
            ['IllegalArgumentError', 'SchemaError'],
        );
    }, Effect.provide(layer)),
);
