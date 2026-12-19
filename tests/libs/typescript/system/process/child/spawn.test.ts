import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { spawn } from '@rasm/process/child/spawn';
import { Context, Effect, Option, References, Stream, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { scriptedSpawner } from '#/scripted-spawner';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACEPARENT = '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01';
const EXTERNAL = Option.getOrThrow(HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent: TRACEPARENT })));
const BAGGAGE = Context.make(HttpTraceContext.CurrentBaggage, HttpTraceContext.baggageFromHeader('tenant=acme'));
const TRACED = Context.add(BAGGAGE, Tracer.ParentSpan, EXTERNAL);

// --- [OPERATIONS] ----------------------------------------------------------------------

const stages = (command: ChildProcess.Command): readonly Pick<ChildProcess.CommandOptions, 'env' | 'extendEnv'>[] => (ChildProcess.isPipedCommand(command) ? [...stages(command.left), ...stages(command.right)] : [{ env: command.options.env, extendEnv: command.options.extendEnv }]);

const environments = Effect.fnUntraced(function* (execution: ReturnType<typeof spawn>) {
    const { commands, service } = yield* scriptedSpawner();
    yield* execution.pipe(Effect.scoped, Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, service));
    return (yield* commands).flatMap(stages);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(spawn, () => {
    it.effect.each([
        { name: 'a short unsampled trace ID padded to 32 digits', context: Context.make(Tracer.ParentSpan, Tracer.externalSpan({ traceId: '1234567890abcdef', spanId: 'fedcba9876543210', sampled: false })), env: { TRACEPARENT: '00-00000000000000001234567890abcdef-fedcba9876543210-00' } },
        { name: 'baggage without a parent span', context: BAGGAGE, env: { BAGGAGE: 'tenant=acme' } },
        { name: 'baggage alone for a span that opts out', context: Context.add(BAGGAGE, Tracer.ParentSpan, Tracer.externalSpan({ ...EXTERNAL, annotations: Context.make(Tracer.DisablePropagation, true) })), env: { BAGGAGE: 'tenant=acme' } },
        { name: 'nothing while tracing is off', context: Context.add(TRACED, References.TracerEnabled, false), env: undefined },
        { name: 'nothing while its fiber disables propagation', context: Context.add(TRACED, Tracer.DisablePropagation, true), env: undefined },
    ])(
        'exports $name',
        Effect.fnUntraced(function* ({ context, env }) {
            assert.deepStrictEqual(yield* environments(spawn(['tool']).pipe(Effect.provide(context))), [{ env, extendEnv: true }]);
        }),
    );

    it.effect.each([
        { name: 'a tracer that exports', context: Context.make(Tracer.Tracer, Tracer.make({ span: (options) => Tracer.nativeTracer.span(options) })) },
        { name: 'an external ancestor', context: Context.make(Tracer.ParentSpan, EXTERNAL) },
    ])(
        'exports the active span under $name',
        Effect.fnUntraced(function* ({ context }) {
            yield* Effect.gen(function* () {
                const { traceId, spanId } = yield* Effect.currentSpan;
                assert.deepStrictEqual(yield* environments(spawn(['tool'])), [{ env: { TRACEPARENT: `00-${traceId}-${spanId}-01` }, extendEnv: true }]);
            }).pipe(Effect.withSpan('inner'), Effect.withSpan('outer'), Effect.provide(context));
        }),
    );

    it.effect(
        'keeps a span no other process can see to itself',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* environments(spawn(['tool']).pipe(Effect.withSpan('inner'), Effect.withSpan('outer'))), [{ env: undefined, extendEnv: true }]);
        }),
    );

    it.effect.each([
        { name: 'isolates argv that asks for it', target: ['tool'] as const, options: { env: { ONLY: '1' }, extendEnv: false }, expected: { env: { ONLY: '1' }, extendEnv: false } },
        { name: 'prefers trace variables the caller sets', target: ['tool'] as const, options: { env: { TRACEPARENT: 'caller', BAGGAGE: 'caller=1', EXTRA: '1' } }, expected: { env: { TRACEPARENT: 'caller', BAGGAGE: 'caller=1', EXTRA: '1' }, extendEnv: true } },
        { name: 'isolates a command that states its environment', target: ChildProcess.make('tool', [], { env: { ONLY: '1' } }), options: {}, expected: { env: { ONLY: '1' }, extendEnv: undefined } },
        { name: 'extends a command that opts into inheritance', target: ChildProcess.make('tool', [], { env: { EXTRA: '1' }, extendEnv: true }), options: {}, expected: { env: { TRACEPARENT, BAGGAGE: 'tenant=acme', EXTRA: '1' }, extendEnv: true } },
        { name: 'prefers the options of the command over its defaults', target: ChildProcess.make('tool', [], { env: { ONLY: '1' }, extendEnv: false }), options: { extendEnv: true }, expected: { env: { ONLY: '1' }, extendEnv: false } },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ target, options, expected }) {
            assert.deepStrictEqual(yield* environments(spawn(target, options).pipe(Effect.provide(TRACED))), [expected]);
        }),
    );

    it.effect(
        'decides inheritance for each pipeline stage on its own',
        Effect.fnUntraced(function* () {
            const pipeline = ChildProcess.make('inheriting').pipe(ChildProcess.pipeTo(ChildProcess.make('isolated', [], { env: { ONLY: '1' } })), ChildProcess.pipeTo(ChildProcess.make('extending', [], { env: { EXTRA: '1' }, extendEnv: true })));
            assert.deepStrictEqual(yield* pipeline.pipe(spawn, Effect.provideService(Tracer.ParentSpan, EXTERNAL), environments), [
                { env: { TRACEPARENT }, extendEnv: true },
                { env: { ONLY: '1' }, extendEnv: undefined },
                { env: { TRACEPARENT, EXTRA: '1' }, extendEnv: true },
            ]);
        }),
    );

    it.layer(layer, { excludeTestServices: true })('operating system', (suite) => {
        suite.effect.each([
            { name: 'spawn', start: (args: readonly string[]) => spawn([process.execPath, ...args], { detached: false }) },
            { name: 'spawn.layer', start: (args: readonly string[]) => ChildProcess.make(process.execPath, args, { detached: false }).pipe(Effect.provide(spawn.layer)) },
        ])(
            'hands a child its original arguments beside trace and baggage through $name',
            Effect.fnUntraced(function* ({ start }) {
                const args = ['two words', '', '-flag'];
                const { stdout, exitCode } = yield* start(['-e', String.raw`process.stdout.write([process.env.TRACEPARENT, process.env.BAGGAGE, ...process.argv.slice(1)].join("\0"))`, '--', ...args]).pipe(Effect.provide(TRACED));
                assert.deepStrictEqual(yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), exitCode], { concurrency: 'unbounded' }), [[TRACEPARENT, 'tenant=acme', ...args].join('\0'), 0]);
            }),
        );
    });
});
