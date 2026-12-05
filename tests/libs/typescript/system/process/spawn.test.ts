import { assert, describe, it } from '@effect/vitest';
import { spawn } from '@rasm/process/spawn';
import { Context, Effect, Layer, References, Ref, Sink, Stream, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(spawn, () => {
    it.effect(
        'propagates W3C TRACEPARENT without B3 for an active span under a non-native tracer',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            yield* Effect.scoped(spawn(['echo', 'hi'])).pipe(Effect.withSpan('parent'), Effect.provideService(Tracer.Tracer, customTracer), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)));
            const [command] = yield* Ref.get(captured);
            assert.isDefined(command);
            assert.isTrue(ChildProcess.isStandardCommand(command));
            if (ChildProcess.isStandardCommand(command)) {
                assert.strictEqual(command.options.extendEnv, true);
                const traceparent = command.options.env?.['TRACEPARENT'];
                assert.isString(traceparent);
                if (typeof traceparent === 'string') {
                    assert.match(traceparent, /^00-[0-9a-f]{32}-[0-9a-f]{16}-0[01]$/u);
                }
                assert.isUndefined(command.options.env?.['B3']);
            }
        }),
    );

    it.effect(
        'propagates TRACEPARENT from an ExternalSpan without an inner Span',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            yield* Effect.scoped(spawn(['echo', 'hi'])).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)));
            const [command] = yield* Ref.get(captured);
            assert.isDefined(command);
            if (ChildProcess.isStandardCommand(command)) {
                assert.strictEqual(command.options.env?.['TRACEPARENT'], EXPECTED_TRACEPARENT);
                assert.isUndefined(command.options.env?.['B3']);
            }
        }),
    );

    it.effect(
        'propagates BAGGAGE when enabled and suppresses both TRACEPARENT and BAGGAGE when disabled',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = captureSpawner(captured);
            const runWith = (overrides: Context.Context<never>) =>
                Effect.scoped(spawn(['echo', 'hi'])).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(HttpTraceContext.CurrentBaggage, BAGGAGE), Effect.provide(overrides), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* runWith(Context.empty());
            yield* runWith(Context.make(References.TracerEnabled, false));
            yield* runWith(Context.make(Tracer.DisablePropagation, true));
            const commands = yield* Ref.get(captured);
            const envs = commands.map((cmd) => (ChildProcess.isStandardCommand(cmd) ? cmd.options.env : undefined));
            assert.deepStrictEqual(envs, [{ TRACEPARENT: EXPECTED_TRACEPARENT, BAGGAGE: 'tenant=acme' }, undefined, undefined]);
        }),
    );

    it.effect(
        'respects extendEnv: false and lets caller env override TRACEPARENT when extending',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = captureSpawner(captured);
            yield* Effect.scoped(spawn(['echo', 'isolated'], { extendEnv: false, env: { ONLY: '1' } })).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* Effect.scoped(spawn(['echo', 'override'], { env: { TRACEPARENT: 'caller', EXTRA: '1' } })).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            const [isolated, merged] = yield* Ref.get(captured);
            assert.isDefined(isolated);
            assert.isDefined(merged);
            if (ChildProcess.isStandardCommand(isolated) && ChildProcess.isStandardCommand(merged)) {
                assert.strictEqual(isolated.options.extendEnv, false);
                assert.deepStrictEqual(isolated.options.env, { ONLY: '1' });
                assert.strictEqual(merged.options.extendEnv, true);
                assert.deepStrictEqual(merged.options.env, { TRACEPARENT: 'caller', EXTRA: '1' });
            }
        }),
    );

    it.effect(
        'injects trace env only into inheriting stages of a ChildProcess.PipedCommand and via spawn.layer',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const pipeline = ChildProcess.make('left').pipe(ChildProcess.pipeTo(ChildProcess.make('isolated', [], { env: { ISOLATED: '1' } })), ChildProcess.pipeTo(ChildProcess.make('extending', [], { env: { KEEP: '1' }, extendEnv: true })));
            yield* pipeline.pipe(spawn, Effect.scoped, Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)));
            yield* Effect.scoped(pipeline).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provide(Layer.provide(spawn.layer, Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, captureSpawner(captured)))));
            const commands = yield* Ref.get(captured);
            assert.strictEqual(commands.length, 2);
            for (const cmd of commands) {
                assert.isTrue(ChildProcess.isPipedCommand(cmd));
                if (ChildProcess.isPipedCommand(cmd) && ChildProcess.isPipedCommand(cmd.left)) {
                    const {
                        left: { left, right: middle },
                        right,
                    } = cmd;
                    assert.isTrue(ChildProcess.isStandardCommand(left) && ChildProcess.isStandardCommand(middle) && ChildProcess.isStandardCommand(right));
                    if (ChildProcess.isStandardCommand(left) && ChildProcess.isStandardCommand(middle) && ChildProcess.isStandardCommand(right)) {
                        assert.deepStrictEqual(left.options.env, { TRACEPARENT: EXPECTED_TRACEPARENT });
                        assert.strictEqual(left.options.extendEnv, true);
                        assert.deepStrictEqual(middle.options.env, { ISOLATED: '1' });
                        assert.isUndefined(middle.options.extendEnv);
                        assert.deepStrictEqual(right.options.env, { TRACEPARENT: EXPECTED_TRACEPARENT, KEEP: '1' });
                        assert.strictEqual(right.options.extendEnv, true);
                    }
                }
            }
        }),
    );
});
