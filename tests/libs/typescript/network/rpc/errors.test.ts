import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Duration, Effect, ErrorReporter, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(RpcError, () => {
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
});
