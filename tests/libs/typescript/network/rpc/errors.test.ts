import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Duration, Effect, ErrorReporter, Schema } from 'effect';
import { HttpServerRespondable } from 'effect/http';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(RpcError, () => {
    it.effect(
        'maps all 7 tagged reasons to JSON-RPC codes, HTTP statuses, ProblemDetails responses, and ErrorReporter metadata',
        Effect.fnUntraced(function* () {
            const cases = [
                { reason: { _tag: 'Unauthorized', detail: 'bad token' } as const, code: -32_001, status: 401, ignore: true, severity: 'Warn' },
                { reason: { _tag: 'Forbidden', detail: 'missing scope' } as const, code: -32_003, status: 403, ignore: true, severity: 'Warn' },
                { reason: { _tag: 'NotFound', resource: 'doc/1' } as const, code: -32_004, status: 404, ignore: true, severity: 'Warn' },
                { reason: { _tag: 'InvalidArgument', detail: 'negative limit' } as const, code: -32_602, status: 400, ignore: true, severity: 'Warn' },
                { reason: { _tag: 'DeadlineExceeded', duration: Duration.seconds(5) } as const, code: -32_054, status: 504, ignore: false, severity: 'Error' },
                { reason: { _tag: 'RateLimited', retryAfter: Duration.seconds(12) } as const, code: -32_029, status: 429, ignore: true, severity: 'Warn' },
                { reason: { _tag: 'Unavailable', detail: 'circuit open', retryAfter: Duration.seconds(3) } as const, code: -32_053, status: 503, ignore: false, severity: 'Error' },
            ] as const;

            yield* Effect.forEach(
                cases,
                Effect.fnUntraced(function* (entry) {
                    const error = RpcError.of(entry.reason, 'rpc.call');
                    const response = yield* HttpServerRespondable.toResponse(error);
                    assert.strictEqual(error.code, entry.code);
                    assert.strictEqual(error.status, entry.status);
                    assert.strictEqual(error[ErrorReporter.ignore], entry.ignore);
                    assert.strictEqual(error[ErrorReporter.severity], entry.severity);
                    assert.strictEqual(response.status, entry.status);
                    assert.strictEqual(response.headers['content-type'], 'application/problem+json');
                }),
                { discard: true },
            );
        }),
    );

    it.effect(
        'sets retry-after for finite delays and omits it for infinite delays',
        Effect.fnUntraced(function* () {
            const finite = yield* HttpServerRespondable.toResponse(RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(15) }, 'ping'));
            const infinite = yield* HttpServerRespondable.toResponse(RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.infinity }, 'ping'));
            const unavailable = yield* HttpServerRespondable.toResponse(RpcError.of({ _tag: 'Unavailable', retryAfter: Duration.seconds(4) }, 'ping'));
            assert.strictEqual(finite.headers['retry-after'], '15');
            assert.strictEqual(infinite.headers['retry-after'], undefined);
            assert.strictEqual(unavailable.headers['retry-after'], '4');
        }),
    );

    it.effect(
        'round-trips through Schema JSON codec without leaking cause and derives OpenRPC error descriptors',
        Effect.fnUntraced(function* () {
            const codec = Schema.toCodecJson(RpcError);
            const original = RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.millis(250) }, 'jobs.run');
            const encoded = yield* Schema.encodeEffect(codec)(original);
            const decoded = yield* Schema.decodeEffect(codec)(encoded);
            assert.strictEqual(decoded._tag, 'RpcError');
            assert.strictEqual(decoded.code, -32_054);
            assert.strictEqual(decoded.subject, 'jobs.run');
            assert.deepStrictEqual(decoded.reason, { _tag: 'DeadlineExceeded', duration: Duration.millis(250) });
            assert.strictEqual(RpcError.openRpcErrors.length, 7);
            assert.strictEqual(RpcError.openRpcErrors[0]?.code, -32_001);
        }),
    );
});
