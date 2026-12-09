import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Duration, Effect, ErrorReporter, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(RpcError, () => {
    it.each([
        { reason: { _tag: 'Unauthorized', detail: 'bad token' } as const, code: -32_001, status: 401, ignore: true, severity: 'Warn' },
        { reason: { _tag: 'Forbidden', detail: 'missing scope' } as const, code: -32_003, status: 403, ignore: true, severity: 'Warn' },
        { reason: { _tag: 'NotFound', resource: 'doc/1' } as const, code: -32_004, status: 404, ignore: true, severity: 'Warn' },
        { reason: { _tag: 'InvalidArgument', detail: 'negative limit' } as const, code: -32_602, status: 400, ignore: true, severity: 'Warn' },
        { reason: { _tag: 'DeadlineExceeded', duration: Duration.seconds(5) } as const, code: -32_054, status: 504, ignore: false, severity: 'Error' },
        { reason: { _tag: 'RateLimited', retryAfter: Duration.seconds(12) } as const, code: -32_029, status: 429, ignore: true, severity: 'Warn' },
        { reason: { _tag: 'Unavailable', detail: 'circuit open', retryAfter: Duration.seconds(3) } as const, code: -32_053, status: 503, ignore: false, severity: 'Error' },
    ] as const)('maps $reason._tag to code $code, status $status, and ErrorReporter metadata', ({ reason, code, status, ignore, severity }) => {
        const error = RpcError.of(reason, 'rpc.call');
        assert.deepStrictEqual({ code: error.code, status: error.status, ignore: error[ErrorReporter.ignore], severity: error[ErrorReporter.severity] }, { code, status, ignore, severity });
    });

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
