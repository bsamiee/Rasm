import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { MessageSignature } from '@rasm/http/message/signature';
import { Egress } from '@rasm/http/policy/egress';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Array, Cause, Duration, Effect, Fiber, Layer, Number, Ref, Redacted } from 'effect';
import { FetchHttpClient, HttpClientError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { CircuitBreaker, RateLimiter } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { DeliveryFixture } from '#/delivery-fixture';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport, endpoint } = DeliveryFixture;

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            const sender = yield* Sender.make({
                endpoint,
                secrets: [Redacted.make(Fixture.vectors.standard.secret)],
                egress: Egress.permissive,
                rateLimiter: { limiter, limit: 1, window: '1 second', times: 0 },
            });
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
