import { layer } from '@effect/platform-node/NodeServices';
import { assert, it, vi } from '@effect/vitest';
import { inheritProcess } from '@rasm/process/inherit';
import { Bytes, Context, Effect, Layer, References, Schema, Sink, Stdio, Stream, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const EXTERNAL = Tracer.externalSpan({ traceId: '0123456789abcdef0123456789abcdef', spanId: '0123456789abcdef' });
const TRACEPARENT = `00-${EXTERNAL.traceId}-${EXTERNAL.spanId}-01`;
const BAGGAGE = Context.make(HttpTraceContext.CurrentBaggage, HttpTraceContext.baggageFromHeader('tenant=acme'));
const TRACED = Context.add(BAGGAGE, Tracer.ParentSpan, EXTERNAL);

const GROUPS = String.raw`printf '%s\n' "$$"; ps -o pgid= -p "$$"; ps -o pgid= -p "$PPID"`;

const readOutput = Effect.fnUntraced(
    function* (command: ChildProcess.Command, fd?: number) {
        const { stdout, stderr, exitCode, getOutputFd } = yield* command;
        const output = fd === undefined ? stdout : getOutputFd(fd);
        const [printed, errors, code] = yield* Effect.all([output.pipe(Stream.decodeText, Stream.mkString), stderr.pipe(Stream.decodeText, Stream.mkString), exitCode], { concurrency: 'unbounded' });
        assert.strictEqual(code, ChildProcessSpawner.ExitCode(0), errors);
        return printed;
    },
    Effect.scoped,
    Effect.timeout('5 seconds'),
);

const decode = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.String)));
const environment = (options: ChildProcess.CommandOptions = {}) => readOutput(ChildProcess.make(process.execPath, ['-e', 'process.stdout.write(JSON.stringify(process.env))'], options)).pipe(Effect.flatMap(decode));
const context = Effect.map(environment(), (env) => ({ TRACEPARENT: env['TRACEPARENT'], BAGGAGE: env['BAGGAGE'] }));

const answering = (isTerminal: boolean) => Stdio.layerTest({ stdinIsTerminal: Effect.succeed(isTerminal) });
const spawner = Layer.effect(ChildProcessSpawner.ChildProcessSpawner, ChildProcessSpawner.ChildProcessSpawner).pipe(Layer.provide(layer));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provide(inheritProcess(), layer), { excludeTestServices: true })('inheritProcess', (suite) => {
    // --- [TRACE_PROPAGATION]

    suite.effect.each([
        {
            name: 'a short unsampled trace ID padded to 32 digits',
            child: Effect.provideService(context, Tracer.ParentSpan, Tracer.externalSpan({ traceId: '1234567890abcdef', spanId: 'fedcba9876543210', sampled: false })),
            expected: { TRACEPARENT: '00-00000000000000001234567890abcdef-fedcba9876543210-00', BAGGAGE: undefined },
        },
        { name: 'baggage without a parent span', child: Effect.provide(context, BAGGAGE), expected: { TRACEPARENT: undefined, BAGGAGE: 'tenant=acme' } },
        { name: 'baggage alone for a span that opts out', child: Effect.provide(context, Context.add(BAGGAGE, Tracer.ParentSpan, Tracer.externalSpan({ ...EXTERNAL, annotations: Context.make(Tracer.DisablePropagation, true) }))), expected: { TRACEPARENT: undefined, BAGGAGE: 'tenant=acme' } },
        { name: 'the nearest participating ancestor when the active span opts out', child: context.pipe(Effect.withSpan('private', { annotations: Context.make(Tracer.DisablePropagation, true) }), Effect.provideService(Tracer.ParentSpan, EXTERNAL)), expected: { TRACEPARENT, BAGGAGE: undefined } },
        { name: 'nothing while tracing is off', child: Effect.provide(context, Context.add(TRACED, References.TracerEnabled, false)), expected: { TRACEPARENT: undefined, BAGGAGE: undefined } },
        { name: 'no unexported local spans', child: context.pipe(Effect.withSpan('inner'), Effect.withSpan('outer')), expected: { TRACEPARENT: undefined, BAGGAGE: undefined } },
    ])(
        'hands a child $name',
        Effect.fnUntraced(function* ({ child, expected }) {
            assert.deepStrictEqual(yield* child, expected);
        }),
    );

    suite.effect.each([
        { name: 'a supplied tracer', services: Context.make(Tracer.Tracer, Tracer.make({ ...Tracer.nativeTracer })) },
        { name: 'an external ancestor', services: Context.make(Tracer.ParentSpan, EXTERNAL) },
    ])(
        'hands a child the active span under $name',
        Effect.fnUntraced(function* ({ services }) {
            const { span, variables } = yield* Effect.all({ span: Effect.currentSpan, variables: context }).pipe(Effect.withSpan('inner'), Effect.withSpan('outer'), Effect.provide(services));
            assert.strictEqual(variables.TRACEPARENT, `00-${span.traceId}-${span.spanId}-01`);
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
            vi.stubEnv('PARENT', '1');
            const child = yield* Effect.provide(environment({ env: { ONLY: '1' } }), TRACED);
            assert.deepStrictEqual([child['ONLY'], child['PARENT'], child['TRACEPARENT'], child['BAGGAGE']], ['1', undefined, undefined, undefined]);
        }),
    );

    suite.effect.each([
        { name: 'preserves caller-supplied trace variables', env: { TRACEPARENT: 'stated', BAGGAGE: 'stated=1' }, expected: { TRACEPARENT: 'stated', BAGGAGE: 'stated=1' } },
        { name: 'adds trace variables to the extended environment', env: { EXTRA: '1' }, expected: { TRACEPARENT, BAGGAGE: 'tenant=acme', EXTRA: '1' } },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ env, expected }) {
            assert.deepInclude(yield* Effect.provide(environment({ env, extendEnv: true }), TRACED), expected);
        }),
    );

    suite.effect(
        'respects each pipeline stage’s environment policy',
        Effect.fnUntraced(function* () {
            const stage = (options: ChildProcess.CommandOptions) => ChildProcess.make('/bin/sh', ['-c', 'cat && echo "${TRACEPARENT-none}"'], options);
            const pipeline = stage({ stdin: 'ignore' }).pipe(ChildProcess.pipeTo(stage({ env: { PATH: process.env['PATH'] } })), ChildProcess.pipeTo(stage({ env: { EXTRA: '1' }, extendEnv: true })));
            assert.deepStrictEqual(yield* readOutput(pipeline).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL)), `${TRACEPARENT}\nnone\n${TRACEPARENT}\n`);
        }),
    );

    // --- [DESCRIPTORS]

    suite.effect(
        'ends inaccessible inputs and keeps the first stdin and final input descriptor writable',
        Effect.fnUntraced(function* () {
            const options = { additionalFds: { fd4: { type: 'input' } } } as const;
            const sender = ChildProcess.make('/bin/sh', ['-c', 'cat <&4 && cat'], options);
            const receiver = ChildProcess.make('/bin/sh', ['-c', 'cat <&3 && cat && cat <&4'], options);
            const { stdin, getInputFd, stdout, exitCode } = yield* ChildProcess.pipeTo(sender, receiver, { to: 'fd3' });
            const [printed, code] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), exitCode, Stream.run(Stream.encodeText(Stream.succeed('first')), stdin), Stream.run(Stream.encodeText(Stream.succeed('last')), getInputFd(4))], { concurrency: 'unbounded' });
            assert.deepStrictEqual([printed, code], ['firstlast', ChildProcessSpawner.ExitCode(0)]);
        }, Effect.timeout('5 seconds')),
    );

    suite.effect(
        'keeps the sender’s input stream and the receiver’s output sink when a pipe uses both descriptors in reverse',
        Effect.fnUntraced(function* () {
            const stream = Stream.encodeText(Stream.succeed('message\n'));
            const sink = Sink.map(Sink.collect<Uint8Array>(), (chunks) => Bytes.concat([new TextEncoder().encode('reported '), ...chunks]));
            const sender = ChildProcess.make('/bin/sh', ['-c', 'read -r line <&3 && echo "sent $line" >&3'], { additionalFds: { fd3: { type: 'input', stream } } });
            const receiver = ChildProcess.make('/bin/sh', ['-c', 'read -r line <&3 && echo "received $line" >&3'], { additionalFds: { fd03: { type: 'output', sink } } });
            const pipeline = ChildProcess.pipeTo(sender, receiver, { from: 'fd3', to: 'fd3' });
            assert.strictEqual(yield* readOutput(pipeline, 3), 'reported received sent message\n');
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
            const printed = yield* readOutput(ChildProcess.make('/bin/sh', ['-c', GROUPS])).pipe(Effect.provide(Layer.provide(inheritProcess({ stdin }), [spawner, stdio])));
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
            const printed = yield* readOutput(ChildProcess.pipeTo(source, receiver, { to })).pipe(Effect.provide(Layer.provide(inheritProcess(), [spawner, answering(true)])));
            const [line, pid, group, parentGroup] = printed.trim().split(/\s+/v);
            assert.match(printed, /^\S+\s+\d+\s+\d+\s+\d+\s*$/v);
            assert.deepStrictEqual({ line, group }, { line: 'upstream', group: isLeader ? pid : parentGroup });
        }),
    );
});
