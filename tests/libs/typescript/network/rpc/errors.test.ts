import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Duration, Effect, ErrorReporter, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CATALOG = [
    { reason: { _tag: 'Unauthorized', detail: 'bad token' }, code: -32_001, status: 401, ignore: true, severity: 'Warn', message: 'Unauthorized' },
    { reason: { _tag: 'Forbidden', detail: 'missing scope' }, code: -32_003, status: 403, ignore: true, severity: 'Warn', message: 'Forbidden' },
    { reason: { _tag: 'NotFound', resource: 'doc/1' }, code: -32_004, status: 404, ignore: true, severity: 'Warn', message: 'Not Found' },
    { reason: { _tag: 'InvalidArgument', detail: 'negative limit' }, code: -32_602, status: 400, ignore: true, severity: 'Warn', message: 'Invalid Argument' },
    { reason: { _tag: 'DeadlineExceeded', duration: Duration.seconds(5) }, code: -32_054, status: 504, ignore: false, severity: 'Error', message: 'Deadline Exceeded' },
    { reason: { _tag: 'RateLimited', retryAfter: Duration.seconds(12) }, code: -32_029, status: 429, ignore: true, severity: 'Warn', message: 'Rate Limited' },
    { reason: { _tag: 'Unavailable', detail: 'circuit open', retryAfter: Duration.seconds(3) }, code: -32_053, status: 503, ignore: false, severity: 'Error', message: 'Unavailable' },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(RpcError, () => {
    it.each(CATALOG)('maps $reason._tag to code $code, status $status, and ErrorReporter metadata', ({ reason, code, status, ignore, severity }) => {
        const error = RpcError.from(reason, 'rpc.call')();
        assert.deepStrictEqual({ reason: error.reason, subject: error.subject, code: error.code, status: error.status, ignore: error[ErrorReporter.ignore], severity: error[ErrorReporter.severity] }, { reason, subject: 'rpc.call', code, status, ignore, severity });
    });

    it.effect(
        'decodes the public wire error without retaining an unrelated cause or exposing it to reporting',
        Effect.fnUntraced(function* () {
            const codec = Schema.toCodecJson(RpcError);
            const wire = { _tag: 'RpcError', code: -32_054, subject: 'jobs.run', message: 'jobs.run: deadline exceeded (250ms)', reason: { _tag: 'DeadlineExceeded', duration: { _tag: 'Millis', value: 250 } } } as const;
            const withCause = { ...wire, cause: { message: 'internal diagnostic' } };
            const decoded = yield* Schema.decodeEffect(codec)(withCause);
            assert.deepStrictEqual(decoded.reason, { _tag: 'DeadlineExceeded', duration: Duration.millis(250) });
            assert.deepStrictEqual(yield* Schema.encodeEffect(codec)(decoded), wire);
            assert.deepStrictEqual(ErrorReporter.getAttributes(decoded), { code: -32_054, reason: 'DeadlineExceeded', subject: 'jobs.run', duration: '250ms' });
        }),
    );

    it('publishes the complete OpenRPC error catalog', () => {
        assert.sameDeepMembers(
            [...RpcError.openRpcErrors],
            CATALOG.map(({ code, message }) => ({ code, message })),
        );
    });
});
