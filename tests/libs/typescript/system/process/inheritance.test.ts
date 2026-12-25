import { layer as nodeSpawner } from '@effect/platform-node/NodeChildProcessSpawner';
import { layer as nodeFileSystem } from '@effect/platform-node/NodeFileSystem';
import { layer as nodePath } from '@effect/platform-node/NodePath';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { ProcessInheritance } from '@rasm/process/inheritance';
import { Context, Effect, Layer, Option, Record, References, Stdio, Stream, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { ChildProcess } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const TRACEPARENT = '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01';
const EXTERNAL = Option.getOrThrow(HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent: TRACEPARENT })));
const BAGGAGE = Context.make(HttpTraceContext.CurrentBaggage, HttpTraceContext.baggageFromHeader('tenant=acme'));
const TRACED = Context.add(BAGGAGE, Tracer.ParentSpan, EXTERNAL);

const readStdout = Effect.fnUntraced(function* (command: ChildProcess.Command) {
    const { stdout, exitCode } = yield* command;
    const [printed, code] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), exitCode], { concurrency: 'unbounded' });
    assert.strictEqual(code, 0);
    return printed;
}, Effect.scoped);

const environment = (options: ChildProcess.CommandOptions = {}) =>
    ChildProcess.make('/usr/bin/env', ['-0'], options).pipe(
        readStdout,
        Effect.map((printed) => Record.fromEntries(printed.split('\0').flatMap((entry) => (entry === '' ? [] : [[entry.slice(0, entry.indexOf('=')), entry.slice(entry.indexOf('=') + 1)] as const])))),
    );
const context = Effect.map(environment(), ({ TRACEPARENT: traceparent, BAGGAGE: baggage }) => ({ traceparent, baggage }));

// --- [TESTS] ---------------------------------------------------------------------------

suite(Layer.provideMerge(ProcessInheritance.layer(), layer), { excludeTestServices: true })('ProcessInheritance', (it) => {
    it.effect.each([
        { name: 'a short unsampled trace ID padded to 32 digits', services: Context.make(Tracer.ParentSpan, Tracer.externalSpan({ traceId: '1234567890abcdef', spanId: 'fedcba9876543210', sampled: false })), expected: { traceparent: '00-00000000000000001234567890abcdef-fedcba9876543210-00', baggage: undefined } },
        { name: 'baggage without a parent span', services: BAGGAGE, expected: { traceparent: undefined, baggage: 'tenant=acme' } },
        { name: 'baggage alone for a span that opts out', services: Context.add(BAGGAGE, Tracer.ParentSpan, Tracer.externalSpan({ ...EXTERNAL, annotations: Context.make(Tracer.DisablePropagation, true) })), expected: { traceparent: undefined, baggage: 'tenant=acme' } },
        { name: 'nothing while tracing is off', services: Context.add(TRACED, References.TracerEnabled, false), expected: { traceparent: undefined, baggage: undefined } },
        { name: 'nothing while its fiber disables propagation', services: Context.add(TRACED, Tracer.DisablePropagation, true), expected: { traceparent: undefined, baggage: undefined } },
    ])(
        'hands a child $name',
        Effect.fnUntraced(function* ({ services, expected }) {
            assert.deepStrictEqual(yield* Effect.provide(context, services), expected);
        }),
    );

    it.effect.each([
        { name: 'a tracer that exports', services: Context.make(Tracer.Tracer, Tracer.make({ span: (options) => Tracer.nativeTracer.span(options) })) },
        { name: 'an external ancestor', services: Context.make(Tracer.ParentSpan, EXTERNAL) },
    ])(
        'hands a child the active span under $name',
        Effect.fnUntraced(function* ({ services }) {
            const { span, variables } = yield* Effect.all({ span: Effect.currentSpan, variables: context }).pipe(Effect.withSpan('inner'), Effect.withSpan('outer'), Effect.provide(services));
            assert.strictEqual(variables.traceparent, `00-${span.traceId}-${span.spanId}-01`);
        }),
    );

    it.effect(
        'hands a child the nearest span that takes part, where the active one opts out',
        Effect.fnUntraced(function* () {
            const variables = yield* context.pipe(Effect.withSpan('private', { annotations: Context.make(Tracer.DisablePropagation, true) }), Effect.provideService(Tracer.ParentSpan, EXTERNAL));
            assert.strictEqual(variables.traceparent, TRACEPARENT);
        }),
    );

    it.effect(
        'keeps a span no other process can see to itself',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* context.pipe(Effect.withSpan('inner'), Effect.withSpan('outer')), { traceparent: undefined, baggage: undefined });
        }),
    );

    it.effect.each([
        { name: 'leaves an isolated environment as stated', options: { env: { ONLY: '1' } }, expected: { ONLY: '1' } },
        { name: 'keeps a trace variable the caller states', options: { env: { TRACEPARENT: 'stated', BAGGAGE: 'stated=1' }, extendEnv: true }, expected: { TRACEPARENT: 'stated', BAGGAGE: 'stated=1' } },
        { name: 'joins the variables of an extended environment', options: { env: { EXTRA: '1' }, extendEnv: true }, expected: { TRACEPARENT, BAGGAGE: 'tenant=acme', EXTRA: '1' } },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ options, expected }) {
            const variables = yield* environment(options).pipe(Effect.provide(TRACED));
            assert.deepStrictEqual(options.extendEnv === true ? Record.filter(variables, (_, name) => Object.hasOwn(expected, name)) : variables, expected);
        }),
    );

    it.effect(
        'decides for each command of a pipeline on its own',
        Effect.fnUntraced(function* () {
            const stage = (options: ChildProcess.CommandOptions) => ChildProcess.make('/bin/sh', ['-c', 'while read -r line; do echo "$line"; done; echo "${TRACEPARENT-none}"'], options);
            const pipeline = stage({ stdin: 'ignore' }).pipe(ChildProcess.pipeTo(stage({ env: { ONLY: '1' } })), ChildProcess.pipeTo(stage({ env: { EXTRA: '1' }, extendEnv: true })));
            assert.deepStrictEqual(yield* readStdout(pipeline).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL)), `${TRACEPARENT}\nnone\n${TRACEPARENT}\n`);
        }),
    );
});

suite(Layer.empty, { excludeTestServices: true })('process group of a child', (it) => {
    const answering = (isTerminal: boolean) => Stdio.layerTest({ stdinIsTerminal: Effect.succeed(isTerminal) });

    it.effect.each([
        { name: 'keeps a child that reads a terminal in the group of its parent, as the terminal stops any other', stdin: 'inherit', stdio: answering(true), isLeader: false },
        { name: 'keeps it there where the host cannot tell what its input is', stdin: 'inherit', stdio: Layer.empty, isLeader: false },
        { name: 'keeps it there for any other descriptor, as the host answers for its own input alone', stdin: 2, stdio: answering(false), isLeader: false },
        { name: 'gives a child that inherits another input a group of its own, which ends with it', stdin: 'inherit', stdio: answering(false), isLeader: true },
        { name: 'gives a child that reads nothing a group of its own, on a terminal too', stdin: 'ignore', stdio: answering(true), isLeader: true },
    ] as const)(
        '$name',
        Effect.fnUntraced(function* ({ stdin, stdio, isLeader }) {
            const spawner = Layer.provide(ProcessInheritance.layer({ stdin }), [Layer.provide(nodeSpawner, [nodeFileSystem, nodePath]), stdio]);
            const printed = yield* readStdout(ChildProcess.make('/bin/sh', ['-c', 'echo $$; ps -o pgid= -p $$'])).pipe(Effect.provide(spawner));
            const [pid, group] = printed.trim().split(/\s+/v);
            assert.strictEqual(pid === group, isLeader);
        }),
    );
});
