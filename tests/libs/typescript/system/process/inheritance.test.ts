import { layer } from '@effect/platform-node/NodeServices';
import { assert, it, vi } from '@effect/vitest';
import { inheritProcess } from '@rasm/process/inheritance';
import { Context, Effect, Layer, Option, Record, References, Stdio, Stream, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const TRACEPARENT = '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01';
const EXTERNAL = Option.getOrThrow(HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent: TRACEPARENT })));
const BAGGAGE = Context.make(HttpTraceContext.CurrentBaggage, HttpTraceContext.baggageFromHeader('tenant=acme'));
const TRACED = Context.add(BAGGAGE, Tracer.ParentSpan, EXTERNAL);
const GROUPS = String.raw`printf '%s\n' "$$"; ps -o pgid= -p "$$"; ps -o pgid= -p "$PPID"`;

const readStdout = Effect.fnUntraced(function* (command: ChildProcess.Command) {
    const { stdout, stderr, exitCode } = yield* command;
    const [printed, errors, code] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), stderr.pipe(Stream.decodeText, Stream.mkString), exitCode], { concurrency: 'unbounded' });
    assert.strictEqual(code, ChildProcessSpawner.ExitCode(0), errors);
    return printed;
}, Effect.scoped);

const environment = (options: ChildProcess.CommandOptions = {}) =>
    ChildProcess.make('/usr/bin/env', ['-0'], options).pipe(
        readStdout,
        Effect.map((printed) =>
            Record.fromIterableWith(printed.split('\0').slice(0, -1), (entry) => {
                const separator = entry.indexOf('=');
                return [entry.slice(0, separator), entry.slice(separator + 1)];
            }),
        ),
    );
const context = Effect.map(environment(), (env) => ({ TRACEPARENT: env['TRACEPARENT'], BAGGAGE: env['BAGGAGE'] }));

const answering = (isTerminal: boolean) => Stdio.layerTest({ stdinIsTerminal: Effect.succeed(isTerminal) });
const spawner = Layer.effect(ChildProcessSpawner.ChildProcessSpawner, ChildProcessSpawner.ChildProcessSpawner).pipe(Layer.provide(layer));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provide(inheritProcess(), layer), { excludeTestServices: true })('inheritProcess', (suite) => {
    // --- [TRACE_PROPAGATION]

    suite.effect.each([
        { name: 'a short unsampled trace ID padded to 32 digits', services: Context.make(Tracer.ParentSpan, Tracer.externalSpan({ traceId: '1234567890abcdef', spanId: 'fedcba9876543210', sampled: false })), expected: { TRACEPARENT: '00-00000000000000001234567890abcdef-fedcba9876543210-00', BAGGAGE: undefined } },
        { name: 'baggage without a parent span', services: BAGGAGE, expected: { TRACEPARENT: undefined, BAGGAGE: 'tenant=acme' } },
        { name: 'baggage alone for a span that opts out', services: Context.add(BAGGAGE, Tracer.ParentSpan, Tracer.externalSpan({ ...EXTERNAL, annotations: Context.make(Tracer.DisablePropagation, true) })), expected: { TRACEPARENT: undefined, BAGGAGE: 'tenant=acme' } },
        { name: 'nothing while tracing is off', services: Context.add(TRACED, References.TracerEnabled, false), expected: { TRACEPARENT: undefined, BAGGAGE: undefined } },
    ])(
        'hands a child $name',
        Effect.fnUntraced(function* ({ services, expected }) {
            assert.deepStrictEqual(yield* Effect.provide(context, services), expected);
        }),
    );

    suite.effect.each([
        { name: 'a tracer that exports', services: Context.make(Tracer.Tracer, Tracer.make({ span: (options) => Tracer.nativeTracer.span(options) })) },
        { name: 'an external ancestor', services: Context.make(Tracer.ParentSpan, EXTERNAL) },
    ])(
        'hands a child the active span under $name',
        Effect.fnUntraced(function* ({ services }) {
            const { span, variables } = yield* Effect.all({ span: Effect.currentSpan, variables: context }).pipe(Effect.withSpan('inner'), Effect.withSpan('outer'), Effect.provide(services));
            assert.strictEqual(variables.TRACEPARENT, `00-${span.traceId}-${span.spanId}-01`);
        }),
    );

    suite.effect(
        'passes the nearest participating ancestor when the active span opts out',
        Effect.fnUntraced(function* () {
            const variables = yield* context.pipe(Effect.withSpan('private', { annotations: Context.make(Tracer.DisablePropagation, true) }), Effect.provideService(Tracer.ParentSpan, EXTERNAL));
            assert.strictEqual(variables.TRACEPARENT, TRACEPARENT);
        }),
    );

    suite.effect(
        'omits unexported local spans',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* context.pipe(Effect.withSpan('inner'), Effect.withSpan('outer')), { TRACEPARENT: undefined, BAGGAGE: undefined });
        }),
    );

    suite.effect(
        'replaces inherited trace carriers with active context and removes them when propagation is disabled',
        Effect.fnUntraced(function* () {
            vi.stubEnv('TRACEPARENT', '00-11111111111111111111111111111111-2222222222222222-00');
            vi.stubEnv('BAGGAGE', 'tenant=ambient');
            const active = Effect.provide(context, TRACED);
            assert.deepStrictEqual(yield* active, { TRACEPARENT, BAGGAGE: 'tenant=acme' });
            assert.deepStrictEqual(yield* Effect.provideService(active, Tracer.DisablePropagation, true), { TRACEPARENT: undefined, BAGGAGE: undefined });
        }),
    );

    // --- [ENVIRONMENT]

    suite.effect(
        'isolates an explicit environment from the parent and its span',
        Effect.fnUntraced(function* () {
            const env = { ONLY: '1' };
            assert.deepStrictEqual(yield* Effect.provide(environment({ env }), TRACED), env);
        }),
    );

    suite.effect.each([
        { name: 'preserves caller-supplied trace variables', options: { env: { TRACEPARENT: 'stated', BAGGAGE: 'stated=1' }, extendEnv: true }, expected: { TRACEPARENT: 'stated', BAGGAGE: 'stated=1' } },
        { name: 'adds trace variables to the extended environment', options: { env: { EXTRA: '1' }, extendEnv: true }, expected: { TRACEPARENT, BAGGAGE: 'tenant=acme', EXTRA: '1' } },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ options, expected }) {
            const variables = yield* environment(options).pipe(Effect.provide(TRACED));
            assert.deepStrictEqual(
                Record.filter(variables, (_, name) => Object.hasOwn(expected, name)),
                expected,
            );
        }),
    );

    suite.effect(
        'respects each pipeline stage’s environment policy',
        Effect.fnUntraced(function* () {
            const stage = (options: ChildProcess.CommandOptions) => ChildProcess.make('/bin/sh', ['-c', 'while read -r line; do echo "$line"; done; echo "${TRACEPARENT-none}"'], options);
            const pipeline = stage({ stdin: 'ignore' }).pipe(ChildProcess.pipeTo(stage({ env: { ONLY: '1' } })), ChildProcess.pipeTo(stage({ env: { EXTRA: '1' }, extendEnv: true })));
            assert.deepStrictEqual(yield* readStdout(pipeline).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL)), `${TRACEPARENT}\nnone\n${TRACEPARENT}\n`);
        }),
    );
});

it.layer(Layer.empty, { excludeTestServices: true })('process group of a child', (suite) => {
    suite.effect.each([
        { name: 'keeps a terminal reader in the parent’s process group', stdin: 'inherit', stdio: answering(true), isLeader: false },
        { name: 'shares the parent group when the terminal state is unknown', stdin: 'inherit', stdio: Layer.empty, isLeader: false },
        { name: 'shares the parent group when stdin uses another descriptor', stdin: 2, stdio: answering(false), isLeader: false },
        { name: 'starts a separate group for inherited nonterminal input', stdin: 'inherit', stdio: answering(false), isLeader: true },
        { name: 'treats descriptor zero in stdin options as inheriting the parent input', stdin: { stream: 0 }, stdio: answering(false), isLeader: true },
        { name: 'starts a separate group when stdin ignores the terminal', stdin: 'ignore', stdio: answering(true), isLeader: true },
    ] as const)(
        '$name',
        Effect.fnUntraced(function* ({ stdin, stdio, isLeader }) {
            const printed = yield* readStdout(ChildProcess.make('/bin/sh', ['-c', GROUPS])).pipe(Effect.provide(Layer.provide(inheritProcess({ stdin }), [spawner, stdio])));
            const [pid, group, parentGroup] = printed.trim().split(/\s+/v);
            assert.match(printed, /^\s*\d+\s+\d+\s+\d+\s*$/v);
            assert.strictEqual(group, isLeader ? pid : parentGroup);
        }),
    );

    suite.effect.each([
        { to: 'stdin', input: '', isLeader: true },
        { to: 'fd3', input: ' <&3', isLeader: false },
    ] as const)(
        'bases terminal attachment on the effective stdin when a pipe feeds $to',
        Effect.fnUntraced(function* ({ to, input, isLeader }) {
            const source = ChildProcess.make('/bin/sh', ['-c', 'echo upstream'], { stdin: 'ignore' });
            const receiver = ChildProcess.make('/bin/sh', ['-c', String.raw`IFS= read -r line${input} && printf '%s\n' "$line" && { ${GROUPS}; }`], { stdin: 'inherit' });
            const printed = yield* readStdout(ChildProcess.pipeTo(source, receiver, { to })).pipe(Effect.provide(Layer.provide(inheritProcess(), [spawner, answering(true)])));
            const [line, pid, group, parentGroup] = printed.trim().split(/\s+/v);
            assert.match(printed, /^\S+\s+\d+\s+\d+\s+\d+\s*$/v);
            assert.deepStrictEqual({ line, group }, { line: 'upstream', group: isLeader ? pid : parentGroup });
        }),
    );
});
