import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertTrue } from '@effect/vitest/utils';
import { spawn } from '@rasm/process/spawn';
import { Context, Effect, Layer, Option, Predicate, Ref, References, Sink, Stream, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTERNAL = Tracer.externalSpan({ traceId: '0123456789abcdef0123456789abcdef', spanId: '0123456789abcdef', sampled: true });
const EXPECTED_TRACEPARENT = '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01';
const BAGGAGE = HttpTraceContext.baggageFromHeader('tenant=acme');

// --- [OPERATIONS] ----------------------------------------------------------------------

const emptyHandle = ChildProcessSpawner.makeHandle({
    pid: ChildProcessSpawner.ProcessId(1),
    exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(0)),
    exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }),
    isRunning: Effect.succeed(false),
    kill: () => Effect.void,
    stdin: Sink.drain,
    stdout: Stream.empty,
    stderr: Stream.empty,
    all: Stream.empty,
    getInputFd: () => Sink.drain,
    getOutputFd: () => Stream.empty,
    unref: Effect.succeed(Effect.void),
});

const captureSpawner = (captured: Ref.Ref<readonly ChildProcess.Command[]>) =>
    ChildProcessSpawner.make((command) =>
        Effect.as(
            Ref.update(captured, (all) => [...all, command]),
            emptyHandle,
        ),
    );

const customTracer = Tracer.make({
    span: (options) => Tracer.nativeTracer.span(options),
});

const decodeTraceparent = (traceparent: string) => Option.map(HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent })), ({ traceId, spanId, sampled }) => ({ traceId, spanId, sampled }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(spawn, () => {
    it.effect(
        'propagates W3C TRACEPARENT without B3 for active non-native and externally parented native spans, and skips local native spans',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = captureSpawner(captured);
            yield* Effect.scoped(spawn(['echo', 'custom'])).pipe(Effect.withSpan('parent'), Effect.provideService(Tracer.Tracer, customTracer), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* Effect.scoped(spawn(['echo', 'native-root'])).pipe(Effect.withSpan('root'), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* Effect.scoped(spawn(['echo', 'native-nested'])).pipe(Effect.withSpan('inner'), Effect.withSpan('outer'), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* Effect.scoped(spawn(['echo', 'native-child'])).pipe(Effect.withSpan('child'), Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            const [customCmd, nativeRootCmd, nativeNestedCmd, nativeChildCmd] = yield* Ref.get(captured);
            assertDefined(customCmd);
            assertDefined(nativeRootCmd);
            assertDefined(nativeNestedCmd);
            assertDefined(nativeChildCmd);
            assertTrue(ChildProcess.isStandardCommand(customCmd));
            assertTrue(ChildProcess.isStandardCommand(nativeRootCmd));
            assertTrue(ChildProcess.isStandardCommand(nativeNestedCmd));
            assertTrue(ChildProcess.isStandardCommand(nativeChildCmd));

            assert.strictEqual(customCmd.options.extendEnv, true);
            const customTp = customCmd.options.env?.['TRACEPARENT'];
            assertTrue(Predicate.isString(customTp));
            const decodedCustom = decodeTraceparent(customTp);
            assertTrue(Option.isSome(decodedCustom));
            assert.isUndefined(customCmd.options.env?.['B3']);

            assert.isUndefined(nativeRootCmd.options.env);
            assert.isUndefined(nativeNestedCmd.options.env);

            const childTp = nativeChildCmd.options.env?.['TRACEPARENT'];
            assertTrue(Predicate.isString(childTp));
            const decodedChild = decodeTraceparent(childTp);
            assertTrue(Option.isSome(decodedChild));
            assert.strictEqual(decodedChild.value.traceId, EXTERNAL.traceId);
            assert.notStrictEqual(decodedChild.value.spanId, EXTERNAL.spanId);
            assert.strictEqual(decodedChild.value.sampled, true);
        }),
    );

    it.effect.each([
        {
            name: 'sampled 32-char traceId',
            span: EXTERNAL,
            expectedHeader: EXPECTED_TRACEPARENT,
            expectedDecoded: { traceId: '0123456789abcdef0123456789abcdef', spanId: '0123456789abcdef', sampled: true },
        },
        {
            name: 'unsampled short traceId padded to 32 hex chars',
            span: Tracer.externalSpan({ traceId: '1234567890abcdef', spanId: 'fedcba9876543210', sampled: false }),
            expectedHeader: '00-00000000000000001234567890abcdef-fedcba9876543210-00',
            expectedDecoded: { traceId: '00000000000000001234567890abcdef', spanId: 'fedcba9876543210', sampled: false },
        },
    ])(
        'encodes ExternalSpan ($name) as valid W3C TRACEPARENT round-tripping through HttpTraceContext.w3c',
        Effect.fnUntraced(function* ({ span, expectedHeader, expectedDecoded }) {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            yield* Effect.scoped(spawn(['echo', 'hi'])).pipe(Effect.provideService(Tracer.ParentSpan, span), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)));
            const [command] = yield* Ref.get(captured);
            assertDefined(command);
            assertTrue(ChildProcess.isStandardCommand(command));
            const traceparent = command.options.env?.['TRACEPARENT'];
            assertTrue(Predicate.isString(traceparent));
            assert.strictEqual(traceparent, expectedHeader);
            assert.isUndefined(command.options.env?.['B3']);
            assert.deepStrictEqual(decodeTraceparent(traceparent), Option.some(expectedDecoded));
        }),
    );

    it.effect(
        'propagates BAGGAGE with or without span, suppresses span via annotation, and suppresses both via fiber flags',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = captureSpawner(captured);
            const annotatedNoProp = Tracer.externalSpan({
                traceId: EXTERNAL.traceId,
                spanId: EXTERNAL.spanId,
                sampled: true,
                annotations: Context.make(Tracer.DisablePropagation, true),
            });
            const runWith = (overrides: Context.Context<never>) => Effect.scoped(spawn(['echo', 'hi'])).pipe(Effect.provideService(HttpTraceContext.CurrentBaggage, BAGGAGE), Effect.provide(overrides), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* runWith(Context.make(Tracer.ParentSpan, EXTERNAL));
            yield* runWith(Context.empty());
            yield* runWith(Context.make(Tracer.ParentSpan, annotatedNoProp));
            yield* runWith(Context.make(Tracer.ParentSpan, EXTERNAL).pipe(Context.add(References.TracerEnabled, false)));
            yield* runWith(Context.make(Tracer.ParentSpan, EXTERNAL).pipe(Context.add(Tracer.DisablePropagation, true)));
            const commands = yield* Ref.get(captured);
            const envs = commands.map((cmd) => {
                assertTrue(ChildProcess.isStandardCommand(cmd));
                return cmd.options.env;
            });
            assert.deepStrictEqual(envs, [{ TRACEPARENT: EXPECTED_TRACEPARENT, BAGGAGE: 'tenant=acme' }, { BAGGAGE: 'tenant=acme' }, { BAGGAGE: 'tenant=acme' }, undefined, undefined]);
        }),
    );

    it.effect(
        'respects extendEnv: false, merges TRACEPARENT into argv env by default, and lets caller env override TRACEPARENT',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = captureSpawner(captured);
            yield* Effect.scoped(spawn(['echo', 'isolated'], { extendEnv: false, env: { ONLY: '1' } })).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* Effect.scoped(spawn(['echo', 'merged'], { env: { EXTRA: '1' } })).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* Effect.scoped(spawn(['echo', 'override'], { env: { TRACEPARENT: 'caller', EXTRA: '1' } })).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            const [isolated, merged, overridden] = yield* Ref.get(captured);
            assertDefined(isolated);
            assertDefined(merged);
            assertDefined(overridden);
            assertTrue(ChildProcess.isStandardCommand(isolated));
            assertTrue(ChildProcess.isStandardCommand(merged));
            assertTrue(ChildProcess.isStandardCommand(overridden));
            assert.strictEqual(isolated.options.extendEnv, false);
            assert.deepStrictEqual(isolated.options.env, { ONLY: '1' });
            assert.strictEqual(merged.options.extendEnv, true);
            assert.deepStrictEqual(merged.options.env, { TRACEPARENT: EXPECTED_TRACEPARENT, EXTRA: '1' });
            assert.strictEqual(overridden.options.extendEnv, true);
            assert.deepStrictEqual(overridden.options.env, { TRACEPARENT: 'caller', EXTRA: '1' });
        }),
    );

    it.effect(
        'injects trace env only into inheriting stages of a PipedCommand preserving pipe options and via spawn.layer',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const pipeline = ChildProcess.make('left').pipe(ChildProcess.pipeTo(ChildProcess.make('isolated', [], { env: { ISOLATED: '1' } }), { from: 'stderr' }), ChildProcess.pipeTo(ChildProcess.make('extending', [], { env: { KEEP: '1' }, extendEnv: true })));
            yield* pipeline.pipe(spawn, Effect.scoped, Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)));
            yield* Effect.scoped(pipeline).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provide(Layer.provide(spawn.layer, Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)))));
            const commands = yield* Ref.get(captured);
            assert.strictEqual(commands.length, 2);
            for (const cmd of commands) {
                assertTrue(ChildProcess.isPipedCommand(cmd));
                assertTrue(ChildProcess.isPipedCommand(cmd.left));
                assert.strictEqual(cmd.left.options.from, 'stderr');
                const {
                    left: { left, right: middle },
                    right,
                } = cmd;
                assertTrue(ChildProcess.isStandardCommand(left));
                assertTrue(ChildProcess.isStandardCommand(middle));
                assertTrue(ChildProcess.isStandardCommand(right));
                assert.deepStrictEqual(left.options.env, { TRACEPARENT: EXPECTED_TRACEPARENT });
                assert.strictEqual(left.options.extendEnv, true);
                assert.deepStrictEqual(middle.options.env, { ISOLATED: '1' });
                assert.isUndefined(middle.options.extendEnv);
                assert.deepStrictEqual(right.options.env, { TRACEPARENT: EXPECTED_TRACEPARENT, KEEP: '1' });
                assert.strictEqual(right.options.extendEnv, true);
            }
        }),
    );
});
