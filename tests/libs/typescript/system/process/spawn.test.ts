import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertSome, assertTrue } from '@effect/vitest/utils';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Context, Effect, Layer, Option, Predicate, Ref, References, Sink, Stream, Tracer } from 'effect';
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

const captureSpawner = (captured: Ref.Ref<readonly ChildProcess.Command[]>) => ChildProcessSpawner.make((command) => captured.pipe(Ref.update(Array.append(command)), Effect.as(emptyHandle)));

const captureCommand = Effect.fnUntraced(function* (execution: ReturnType<typeof spawn>) {
    const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
    yield* execution.pipe(Effect.scoped, Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)));
    const commands = yield* Ref.get(captured);
    assert.lengthOf(commands, 1);
    const [command] = commands;
    assertDefined(command);
    return command;
});

const captureStandard = Effect.fnUntraced(function* (execution: ReturnType<typeof spawn>) {
    const command = yield* captureCommand(execution);
    assertTrue(ChildProcess.isStandardCommand(command));
    return command;
});

const customTracer = Tracer.make({
    span: (options) => Tracer.nativeTracer.span(options),
});

const decodeTraceparent = (traceparent: string) => Option.map(HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent })), ({ traceId, spanId, sampled }) => ({ traceId, spanId, sampled }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(spawn, () => {
    it.effect.each([
        { name: 'sampled 32-char traceId', span: EXTERNAL, header: EXPECTED_TRACEPARENT, decoded: { traceId: '0123456789abcdef0123456789abcdef', spanId: '0123456789abcdef', sampled: true } },
        { name: 'unsampled short traceId', span: Tracer.externalSpan({ traceId: '1234567890abcdef', spanId: 'fedcba9876543210', sampled: false }), header: '00-00000000000000001234567890abcdef-fedcba9876543210-00', decoded: { traceId: '00000000000000001234567890abcdef', spanId: 'fedcba9876543210', sampled: false } },
    ])(
        'encodes $name as W3C TRACEPARENT without B3',
        Effect.fnUntraced(function* ({ span, header, decoded }) {
            const command = yield* captureStandard(spawn(['echo', 'hi']).pipe(Effect.provideService(Tracer.ParentSpan, span)));
            assert.deepStrictEqual(command.options.env, { TRACEPARENT: header });
            assert.strictEqual(command.options.extendEnv, true);
            assert.deepStrictEqual(decodeTraceparent(header), Option.some(decoded));
        }),
    );

    it.effect(
        'propagates the active span when using a non-native tracer',
        Effect.fnUntraced(
            function* () {
                const { spanId, traceId, sampled } = yield* Effect.currentSpan;
                const command = yield* captureStandard(spawn(['echo', 'custom']));
                const traceparent = command.options.env?.['TRACEPARENT'];
                assertTrue(Predicate.isString(traceparent));
                assertSome(decodeTraceparent(traceparent), { spanId, traceId, sampled });
                assert.isUndefined(command.options.env?.['B3']);
            },
            Effect.withSpan('parent'),
            Effect.provideService(Tracer.Tracer, customTracer),
        ),
    );

    it.effect.each([
        { name: 'root', spans: ['root'] },
        { name: 'nested', spans: ['inner', 'outer'] },
    ])(
        'does not export a local native $name span',
        Effect.fnUntraced(function* ({ spans }) {
            const execution = Array.reduce(spans, spawn(['echo', 'local']), (effect, name) => effect.pipe(Effect.withSpan(name)));
            const command = yield* captureStandard(execution);
            assert.isUndefined(command.options.env);
        }),
    );

    it.effect.each([
        { name: 'child', traceSpan: 'child', ancestors: [] },
        { name: 'grandchild', traceSpan: 'grandchild', ancestors: ['child'] },
    ])(
        'propagates the active native $name of an external span',
        Effect.fnUntraced(function* ({ traceSpan, ancestors }) {
            const observed = Effect.gen(function* () {
                const active = yield* Effect.currentSpan;
                const command = yield* captureStandard(spawn(['echo', 'external']));
                const traceparent = command.options.env?.['TRACEPARENT'];
                assertTrue(Predicate.isString(traceparent));
                assertSome(decodeTraceparent(traceparent), { traceId: EXTERNAL.traceId, spanId: active.spanId, sampled: true });
                assert.notStrictEqual(active.spanId, EXTERNAL.spanId);
            }).pipe(Effect.withSpan(traceSpan));
            yield* Array.reduce(ancestors, observed, (effect, name) => effect.pipe(Effect.withSpan(name))).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL));
        }),
    );

    it.effect.each([
        { name: 'trace and baggage', overrides: Context.make(Tracer.ParentSpan, EXTERNAL), expected: { TRACEPARENT: EXPECTED_TRACEPARENT, BAGGAGE: 'tenant=acme' } },
        { name: 'baggage without span', overrides: Context.empty(), expected: { BAGGAGE: 'tenant=acme' } },
        {
            name: 'span propagation disabled by its annotation',
            overrides: Context.make(Tracer.ParentSpan, Tracer.externalSpan({ traceId: EXTERNAL.traceId, spanId: EXTERNAL.spanId, sampled: true, annotations: Context.make(Tracer.DisablePropagation, true) })),
            expected: { BAGGAGE: 'tenant=acme' },
        },
        { name: 'tracer disabled', overrides: Context.make(Tracer.ParentSpan, EXTERNAL).pipe(Context.add(References.TracerEnabled, false)), expected: undefined },
        { name: 'fiber disables propagation', overrides: Context.make(Tracer.ParentSpan, EXTERNAL).pipe(Context.add(Tracer.DisablePropagation, true)), expected: undefined },
    ])(
        'exports context for $name',
        Effect.fnUntraced(function* ({ overrides, expected }) {
            const command = yield* captureStandard(spawn(['echo', 'hi']).pipe(Effect.provideService(HttpTraceContext.CurrentBaggage, BAGGAGE), Effect.provide(overrides)));
            assert.deepStrictEqual(command.options.env, expected);
        }),
    );

    it.effect.each([
        { name: 'argv explicitly isolated', target: ['echo', 'isolated'] as const, options: { env: { ONLY: '1' }, extendEnv: false }, expected: { env: { ONLY: '1' }, extendEnv: false } },
        { name: 'argv extends environment by default', target: ['echo', 'merged'] as const, options: { env: { EXTRA: '1' } }, expected: { env: { TRACEPARENT: EXPECTED_TRACEPARENT, EXTRA: '1' }, extendEnv: true } },
        { name: 'argv overrides propagated trace', target: ['echo', 'override'] as const, options: { env: { TRACEPARENT: 'caller', EXTRA: '1' } }, expected: { env: { TRACEPARENT: 'caller', EXTRA: '1' }, extendEnv: true } },
        { name: 'command with explicit environment is isolated by default', target: ChildProcess.make('echo', [], { env: { ONLY: '1' } }), options: {}, expected: { env: { ONLY: '1' }, extendEnv: undefined } },
        { name: 'command with explicit environment opts into inheritance', target: ChildProcess.make('echo', [], { env: { EXTRA: '1' }, extendEnv: true }), options: {}, expected: { env: { TRACEPARENT: EXPECTED_TRACEPARENT, EXTRA: '1' }, extendEnv: true } },
        { name: 'command with no environment inherits', target: ChildProcess.make('echo'), options: {}, expected: { env: { TRACEPARENT: EXPECTED_TRACEPARENT }, extendEnv: true } },
    ])(
        'respects environment inheritance for $name',
        Effect.fnUntraced(function* ({ target, options, expected }) {
            const command = yield* captureStandard(spawn(target, options).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL)));
            assert.deepStrictEqual({ env: command.options.env, extendEnv: command.options.extendEnv }, expected);
        }),
    );

    it.effect(
        'propagates context recursively through inheriting pipeline stages while retaining routing',
        Effect.fnUntraced(function* () {
            const pipeline = ChildProcess.make('left').pipe(ChildProcess.pipeTo(ChildProcess.make('isolated', [], { env: { ISOLATED: '1' } }), { from: 'stderr' }), ChildProcess.pipeTo(ChildProcess.make('extending', [], { env: { KEEP: '1' }, extendEnv: true })));
            const command = yield* pipeline.pipe(spawn, Effect.provideService(Tracer.ParentSpan, EXTERNAL), captureCommand);
            assertTrue(ChildProcess.isPipedCommand(command));
            assertTrue(ChildProcess.isPipedCommand(command.left));
            assertTrue(ChildProcess.isStandardCommand(command.left.left));
            assertTrue(ChildProcess.isStandardCommand(command.left.right));
            assertTrue(ChildProcess.isStandardCommand(command.right));
            assert.strictEqual(command.left.options.from, 'stderr');
            assert.deepStrictEqual([command.left.left.options.env, command.left.right.options.env, command.right.options.env], [{ TRACEPARENT: EXPECTED_TRACEPARENT }, { ISOLATED: '1' }, { TRACEPARENT: EXPECTED_TRACEPARENT, KEEP: '1' }]);
            assert.deepStrictEqual([command.left.left.options.extendEnv, command.left.right.options.extendEnv, command.right.options.extendEnv], [true, undefined, true]);
        }),
    );

    it.effect(
        'provides trace-aware spawning to ordinary ChildProcess users through spawn.layer',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const provider = captured.pipe(captureSpawner, Layer.succeed(ChildProcessSpawner.ChildProcessSpawner));
            yield* ChildProcess.make('echo').pipe(Effect.scoped, Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provide(Layer.provide(spawn.layer, provider)));
            const [command] = yield* Ref.get(captured);
            assertDefined(command);
            assertTrue(ChildProcess.isStandardCommand(command));
            assert.deepStrictEqual(command.options.env, { TRACEPARENT: EXPECTED_TRACEPARENT });
            assert.strictEqual(command.options.extendEnv, true);
        }),
    );
});
