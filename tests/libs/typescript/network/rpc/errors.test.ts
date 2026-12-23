import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Array, Duration, Effect, ErrorReporter, MutableRef, Number, Schema, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'round-trips its wire form and drops the cause a peer adds',
    Effect.fnUntraced(function* () {
        const codec = Schema.toCodecJson(RpcError);
        const wire = { _tag: 'RpcError', code: -32_054, subject: 'jobs.run', message: 'jobs.run: deadline exceeded (250ms)', reason: { _tag: 'DeadlineExceeded', duration: { _tag: 'Millis', value: 250 } } } as const;
        const decoded = yield* Schema.decodeEffect(codec)({ ...wire, cause: { message: 'internal diagnostic' } });
        assert.deepStrictEqual(decoded.reason, { _tag: 'DeadlineExceeded', duration: Duration.millis(250) });
        assert.deepStrictEqual(yield* Schema.encodeEffect(codec)(decoded), wire);
    }),
);

it('gives each reason its own code in the range JSON-RPC 2.0 reserves for servers, or its invalid params code', () => {
    const codes = RpcError.openRpcErrors.map(({ code }) => code);
    assert.lengthOf(new Set(codes), Struct.keys(RpcError.fields.reason.cases).length);
    assert.isTrue(codes.filter((code) => code !== -32_602).every(Number.between({ minimum: -32_099, maximum: -32_000 })));
});

it.effect(
    'reports faults of the server and not mistakes of the caller',
    Effect.fnUntraced(function* () {
        const reported = MutableRef.make<readonly Error[]>([]);
        const reporter = ErrorReporter.make(({ error }) => {
            MutableRef.update(reported, Array.append(error));
        });
        const faults = [RpcError.of({ _tag: 'Unavailable' }, 'jobs.run'), RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.seconds(1) }, 'jobs.run')];
        const mistakes = [RpcError.of({ _tag: 'NotFound' }, 'jobs.run'), RpcError.of({ _tag: 'InvalidArgument', detail: 'negative count' }, 'jobs.run'), RpcError.of({ _tag: 'Unauthorized' }, 'jobs.run'), RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(1) }, 'jobs.run')];
        yield* Effect.forEach([...mistakes, ...faults], (error) => Effect.fail(error).pipe(Effect.withErrorReporting, Effect.ignore)).pipe(Effect.provide(ErrorReporter.layer([reporter])));
        assert.deepStrictEqual(MutableRef.get(reported), faults);
    }),
);
