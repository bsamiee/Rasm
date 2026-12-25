import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ExtendScriptDebugSession } from '@rasm/extendscript/debug-adapter';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import type { DebugProtocol } from '@vscode/debugprotocol';
import { Array, Cause, Context, Deferred, Effect, FileSystem, Layer, Number, Option, Path, Predicate, Queue, Ref, Result, Schema, Struct, Tuple } from 'effect';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const REQUIRED = createRequire(import.meta.url);
const DEBUGGER = fileURLToPath(new URL('./fake-extendscript-debugger.ts', import.meta.url));

// --- [TYPES] ---------------------------------------------------------------------------

const fn = <F extends (...args: never[]) => unknown>() => Schema.declare<F>((value): value is F => Predicate.isFunction(value));
const Control = Schema.Struct({ emit: fn<(sender: string, name: string, body: unknown) => boolean>(), configure: fn<(settings: object) => void>(), snapshot: fn<() => unknown>(), finish: fn<(result: unknown) => void>(), closed: fn<() => Promise<void>>(), launched: fn<() => Promise<void>>() });
const Response = Schema.Struct({ type: Schema.Literal('response'), request_seq: Schema.Int, command: Schema.String, success: Schema.Boolean, body: Schema.optionalKey(Schema.Unknown), message: Schema.optionalKey(Schema.String) });
const Event = Schema.Struct({ type: Schema.Literal('event'), event: Schema.String, body: Schema.optionalKey(Schema.Unknown) });
const Breakpoints = Schema.Struct({ breakpoints: Schema.Array(Schema.Struct({ id: Schema.Int, verified: Schema.Boolean, line: Schema.Int })) });
const HostBreakpoints = Schema.Tuple([
    Schema.Literal('setBreakpoints'),
    Schema.String,
    Schema.Struct({ '@engine': Schema.String, '@flags': Schema.Int, breakpoint: Schema.Array(Schema.Struct({ '@file': Schema.String, '@line': Schema.Int, '#value': Schema.optionalKey(Schema.String), '@hits': Schema.optionalKey(Schema.Int) })) }),
]);
const Scope = Schema.Struct({ name: Schema.String, variablesReference: Schema.Int, expensive: Schema.Boolean });
const Scopes = Schema.Struct({ scopes: Schema.Tuple([Scope, Scope]) });
const Variables = Schema.Struct({ variables: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.String, type: Schema.String, evaluateName: Schema.String, variablesReference: Schema.Int, presentationHint: Schema.optionalKey(Schema.Unknown) })) });
const LaunchCall = Schema.Tuple([Schema.Literal('eval'), Schema.String, Schema.String, Schema.Struct({ file: Schema.String, source: Schema.String, debug: Schema.Int, breakpoints: Schema.Unknown })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeWire = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const readWire = Schema.decodeUnknownResult(Schema.fromJsonString(Schema.Union([Response, Event])));

// --- [FIXTURES] ------------------------------------------------------------------------

class DebuggerCore extends Context.Service<DebuggerCore>()('@rasm/test-extendscript/debug-adapter.test/DebuggerCore', {
    make: Effect.gen(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* temporaryFolder({ 'package.json': '{"type":"module"}', 'debugger.ts': yield* fs.readFileString(DEBUGGER) });
        const core = path.join(folder, 'extension', 'dist', 'core');
        const copy = path.join(folder, 'debugger.ts');
        yield* fs.makeDirectory(core, { recursive: true });
        yield* Effect.forEach(['ESDCore.js', 'ESTK3DebuggingProtocol.js'], (name) => fs.symlink(copy, path.join(core, name)), { discard: true });
        return { fs, path, folder, control: yield* Effect.suspend(() => Schema.decodeUnknownEffect(Control)(REQUIRED(copy))) };
    }),
}) {}

const makeSession = Effect.fnUntraced(function* () {
    const { fs, path, folder, control } = yield* DebuggerCore;
    const target = { specifier: 'indesign', engine: 'main' };
    const specifier = `${target.specifier}-20`;
    control.configure({ specifier, engines: ['other', target.engine] });
    const session = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const client = new ExtendScriptDebugSession({ folder });
            client.setRunAsServer(true);
            return client;
        }),
        (client) =>
            Effect.tryPromise({
                try: () => {
                    const closed = control.closed();
                    client.shutdown();
                    return closed;
                },
                catch: (cause) => new Cause.UnknownError(cause, 'debug session shutdown'),
            }).pipe(Effect.orDie),
    );
    const next = yield* Ref.make(1);
    const responses = new Map<number, Deferred.Deferred<typeof Response.Type>>();
    const events = yield* Queue.unbounded<typeof Event.Type, Schema.SchemaError>();
    yield* Effect.acquireRelease(
        Effect.sync(() =>
            session.onDidSendMessage((message) => {
                Result.match(readWire(writeWire(message)), {
                    onFailure: (failed) => {
                        Queue.failCauseUnsafe(events, Cause.fail(failed));
                    },
                    onSuccess: (frame) =>
                        frame.type === 'event'
                            ? Queue.offerUnsafe(events, frame)
                            : Option.fromUndefinedOr(responses.get(frame.request_seq)).pipe(
                                  Option.map((response) => {
                                      responses.delete(frame.request_seq);
                                      return Deferred.doneUnsafe(response, Effect.succeed(frame));
                                  }),
                              ),
                });
            }),
        ),
        (subscription) =>
            Effect.sync(() => {
                subscription.dispose();
            }),
    );
    const send = Effect.fnUntraced(function* (command: string, args: unknown = {}) {
        const seq = yield* Ref.getAndUpdate(next, Number.increment);
        const response = yield* Deferred.make<typeof Response.Type>();
        responses.set(seq, response);
        const message: DebugProtocol.Request = { seq, type: 'request', command, arguments: args };
        session.handleMessage(message);
        return { response: Deferred.await(response) };
    });
    const request = Effect.fnUntraced(function* (command: string, args?: unknown) {
        const { response } = yield* send(command, args);
        const answered = yield* response;
        assert.isTrue(answered.success, answered.message);
        return answered.body;
    });
    const event = (name: string) =>
        Effect.map(Queue.take(events), (frame) => {
            assert.strictEqual(frame.event, name);
            return frame.body;
        });
    const open = Effect.fnUntraced(function* (command: 'attach' | 'launch', args: unknown, configure: Effect.Effect<unknown, Error> = Effect.void) {
        const { response } = yield* send(command, args);
        const configured = event('initialized').pipe(Effect.andThen(configure), Effect.andThen(request('configurationDone')), Effect.andThen(response));
        return (yield* Effect.raceFirst(response, configured)).success;
    });
    const calls = () => Schema.Unknown.pipe(Schema.Array, Schema.Array, Schema.decodeUnknownSync)(control.snapshot());
    return {
        fs,
        path,
        folder,
        control,
        specifier,
        target,
        request,
        refused: (command: string, args?: unknown) =>
            send(command, args).pipe(
                Effect.flatMap(({ response }) => response),
                Effect.map(({ success }) => !success),
            ),
        event,
        open,
        calls,
        commands: (...names: readonly string[]) => calls().filter(([name]) => Predicate.isString(name) && names.includes(name)),
        launched: Effect.tryPromise({ try: () => control.launched(), catch: (cause) => new Cause.UnknownError(cause) }),
        attach: (linesStartAt1 = true) => Effect.andThen(request('initialize', { linesStartAt1 }), open('attach', target)),
        stopped: (body: object = {}) =>
            Effect.andThen(
                Effect.sync(() => control.emit(specifier, 'OnESTKBreak', { '@engine': target.engine, stack: { frameinfo: 'root' }, ...body })),
                event('stopped'),
            ),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.effect(DebuggerCore, DebuggerCore.make).pipe(Layer.provideMerge(layer)), { buildPerTest: true, excludeTestServices: true })('ExtendScriptDebugSession', (suite) => {
    suite.effect(
        'attaches to the named engine of the application it resolves as the one thread',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            assert.isTrue(yield* session.attach());
            assert.deepStrictEqual(yield* session.request('threads'), { threads: [{ id: 1, name: session.target.engine }] });
            assert.deepStrictEqual(session.commands('resolve', 'running'), [
                ['resolve', session.target.specifier],
                ['running', session.specifier],
            ]);
        }),
    );

    suite.effect.each([
        { refusal: 'an application that is not running', settings: { running: false }, request: {} },
        { refusal: 'an engine the application lacks', settings: {}, request: { engine: 'absent' } },
    ])(
        'refuses to attach to $refusal',
        Effect.fnUntraced(function* ({ settings, request }) {
            const session = yield* makeSession();
            session.control.configure(settings);
            yield* session.request('initialize');
            assert.isFalse(yield* session.open('attach', { ...session.target, ...request }));
        }),
    );

    suite.effect(
        'reports the stop an engine is already held at when the client attaches',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({ stop: { '@engine': session.target.engine, stack: { frameinfo: ['root', 'draw'] } }, frames: [{ '@type': 'script', '@file': 'art.jsx', '@line': 3 }, { '@type': 'native' }] });
            assert.isTrue(yield* session.attach());
            assert.deepStrictEqual(yield* session.event('stopped'), { reason: 'breakpoint', threadId: 1 });
            assert.deepInclude(yield* session.request('stackTrace', { startFrame: 2 }), { totalFrames: 2 });
        }),
    );

    suite.effect(
        'sends breakpoints at host lines for zero-based client lines, verifying only those the host holds for the file',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            const file = session.path.join(session.folder, 'art.jsx');
            session.control.configure({
                active: [
                    { '@file': file, '@line': 3 },
                    { '@file': 'unrelated.jsx', '@line': 9 },
                ],
            });
            yield* session.attach(false);
            const { breakpoints } = yield* Schema.decodeUnknownEffect(Breakpoints)(yield* session.request('setBreakpoints', { source: { path: file }, breakpoints: [{ line: 2, hitCondition: '3' }, { line: 8 }] }));
            assert.deepStrictEqual(breakpoints.map(Struct.pick(['verified', 'line'])), [
                { verified: true, line: 2 },
                { verified: false, line: 8 },
            ]);
            const sent = yield* Schema.decodeUnknownEffect(HostBreakpoints)(session.commands('setBreakpoints').at(-1)).pipe(Effect.map(Tuple.get(2)));
            assert.deepStrictEqual(sent.breakpoint.map(Struct.pick(['@file', '@line', '@hits'])), [
                { '@file': file, '@line': 3, '@hits': 3 },
                { '@file': file, '@line': 9 },
            ]);
        }),
    );

    suite.effect.each([
        { width: 4, logged: ['width=4'] },
        { width: 0, logged: [] },
    ])(
        'compiles a conditional log point to an ExtendScript condition that logs at width $width as $logged and never stops',
        Effect.fnUntraced(function* ({ width, logged }) {
            const session = yield* makeSession();
            const file = session.path.join(session.folder, 'art.jsx');
            yield* session.attach();
            yield* session.request('setBreakpoints', { source: { path: file }, breakpoints: [{ line: 2, condition: 'width > 0', logMessage: 'width={width}' }] });
            const sent = yield* Schema.decodeUnknownEffect(HostBreakpoints)(session.commands('setBreakpoints').at(-1)).pipe(Effect.map(Tuple.get(2)));
            const condition = yield* Effect.fromOption(Array.head(sent.breakpoint).pipe(Option.flatMap((point) => Option.fromNullishOr(point['#value']))));
            const writeln = vi.fn<(line: string) => void>();
            assert.isFalse(runEcmaScript(condition, 3, { width, $: { writeln } }));
            assert.deepStrictEqual(writeln.mock.calls.flat(), logged);
        }),
    );

    suite.effect(
        'stops on caught exceptions only once the client selects that filter',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            yield* session.attach();
            yield* session.request('setBreakpoints', { source: { path: session.path.join(session.folder, 'art.jsx') }, breakpoints: [{ line: 2 }] });
            yield* session.request('setExceptionBreakpoints', { filters: ['caught'] });
            const flags = yield* Effect.forEach(session.commands('setBreakpoints'), (call) => Schema.decodeUnknownEffect(HostBreakpoints)(call).pipe(Effect.map((decoded) => Tuple.get(decoded, 2)['@flags'])));
            assert.deepStrictEqual(flags, [1024, 0]);
        }),
    );

    suite.effect(
        'relays prints and stops of its own engine in its own application alone',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({ frames: [{ '@type': 'script', '@file': 'art.jsx', '@line': 3 }] });
            yield* session.attach();
            session.control.emit(`foreign#${session.target.engine}`, 'OnESTKPrint', { '@engine': session.target.engine, '#value': 'foreign' });
            session.control.emit(session.specifier, 'OnESTKPrint', { '@engine': 'other', '#value': 'other' });
            session.control.emit(session.specifier, 'OnESTKPrint', { '@engine': session.target.engine, '#value': 'drawn' });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'console', output: 'drawn' });
            session.control.emit(session.specifier, 'OnESTKBreak', { '@engine': 'other', stack: { frameinfo: 'root' } });
            assert.deepStrictEqual(yield* session.stopped(), { reason: 'breakpoint', threadId: 1 });
        }),
    );

    suite.effect(
        'reports the client breakpoint the host stopped at by its id',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            const file = session.path.join(session.folder, 'art.jsx');
            session.control.configure({ active: [{ '@file': file, '@line': 3 }], frames: [{ '@type': 'script', '@file': file, '@line': 3 }] });
            yield* session.attach();
            const { breakpoints } = yield* Schema.decodeUnknownEffect(Breakpoints)(yield* session.request('setBreakpoints', { source: { path: file }, breakpoints: [{ line: 3 }] }));
            assert.deepStrictEqual(yield* session.stopped(), { reason: 'breakpoint', threadId: 1, hitBreakpointIds: breakpoints.map(Struct.get('id')) });
        }),
    );

    suite.effect(
        'pages stack frames, serving a frame of no file through its source reference and a file frame at its client line',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            const file = session.path.join(session.folder, 'art.jsx');
            const generatedFrame = { '@type': 'script', '@name': 'draw', '@file': 'generated.jsx', '@line': 7, source: 'var inner = 8;' };
            yield* session.fs.writeFileString(file, 'var width = 4;\nfunction draw() {}');
            session.control.configure({ frames: [{ '@type': 'script', '@file': file, '@line': 3 }, generatedFrame, { '@type': 'native', '@name': 'host' }] });
            yield* session.attach(false);
            yield* session.stopped({ stack: { frameinfo: ['root', 'draw', 'native'] } });
            const page = yield* Schema.decodeUnknownEffect(Schema.Struct({ stackFrames: Schema.Tuple([Schema.Struct({ name: Schema.String, line: Schema.Int, source: Schema.Struct({ name: Schema.String, sourceReference: Schema.Int }) })]), totalFrames: Schema.Int }))(
                yield* session.request('stackTrace', { startFrame: 1, levels: 1 }),
            );
            const [generated] = page.stackFrames;
            assert.deepStrictEqual([generated.name, generated.line, generated.source.name, page.totalFrames], [generatedFrame['@name'], 6, generatedFrame['@file'], 3]);
            assert.deepStrictEqual(yield* session.request('source', { sourceReference: generated.source.sourceReference }), { content: generatedFrame.source });
            assert.deepStrictEqual(yield* session.request('stackTrace', { startFrame: 0, levels: 1 }), { stackFrames: [{ id: 0, name: '[anonymous]', source: { name: session.path.basename(file), path: file, sourceReference: 0 }, line: 2, column: 0 }], totalFrames: 3 });
        }),
    );

    suite.effect(
        'answers an empty page without reading a frame when the start equals the frame count',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({
                frames: [
                    { '@type': 'script', '@name': 'draw', '@file': 'draw.jsx', '@line': 4 },
                    { '@type': 'native', '@name': 'must not read beyond stack' },
                ],
            });
            yield* session.attach();
            yield* session.stopped();
            assert.deepStrictEqual(yield* session.request('stackTrace', { startFrame: 1, levels: 1 }), { stackFrames: [], totalFrames: 1 });
            assert.isEmpty(session.commands('frame'));
        }),
    );

    suite.effect(
        'lists the top-level bindings the frame source declares as its script scope, read-only ones marked, leaving out those inside its functions',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({
                frames: [{ '@type': 'script', '@file': 'art.jsx', '@line': 3, source: 'var width = 4; function draw(hidden) { var inner = hidden; }' }],
                properties: {
                    '': [
                        { '@name': 'width', '@type': 'number', '#value': '4', '@readonly': 'true' },
                        { '@name': 'draw', '@type': 'Function', '#value': 'function draw() {}' },
                        { '@name': 'inner', '@type': 'number', '#value': '8' },
                    ],
                },
            });
            yield* session.attach();
            yield* session.stopped();
            const {
                scopes: [script, global],
            } = yield* Schema.decodeUnknownEffect(Scopes)(yield* session.request('scopes', { frameId: 0 }));
            assert.deepStrictEqual([script.expensive, global.expensive], [false, true]);
            assert.deepStrictEqual(yield* session.request('variables', { variablesReference: script.variablesReference }), {
                variables: [
                    { name: 'width', evaluateName: 'width', value: '4', type: 'number', variablesReference: 0, presentationHint: { attributes: ['readOnly'] } },
                    { name: 'draw', evaluateName: 'draw', value: 'function draw() {}', type: 'Function', variablesReference: 0 },
                ],
            });
        }),
    );

    suite.effect(
        'expands a global object by evaluable member paths, and sets a member through its path',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({
                frames: [{ '@type': 'script', '@file': 'art.jsx', '@line': 3 }],
                properties: { '$.global': [{ '@name': 'document', '@type': 'Object', '#value': '[Document]' }], '$.global["document"]': [{ '@name': 'name', '@type': 'string', '#value': 'Art' }] },
                evaluations: { '$.global["document"]["name"] = ("Draft")': { value: { '@type': 'string', '#value': 'Draft' } } },
            });
            yield* session.attach();
            yield* session.stopped();
            const {
                scopes: [, global],
            } = yield* Schema.decodeUnknownEffect(Scopes)(yield* session.request('scopes', { frameId: 0 }));
            const { variables } = yield* Schema.decodeUnknownEffect(Variables)(yield* session.request('variables', { variablesReference: global.variablesReference }));
            const document = yield* Effect.fromOption(Array.head(variables));
            assert.strictEqual(document.evaluateName, '$.global["document"]');
            assert.deepStrictEqual(yield* session.request('variables', { variablesReference: document.variablesReference }), { variables: [{ name: 'name', evaluateName: '$.global["document"]["name"]', value: 'Art', type: 'string', variablesReference: 0 }] });
            assert.deepStrictEqual(yield* session.request('setVariable', { variablesReference: document.variablesReference, name: 'name', value: '"Draft"' }), { value: 'Draft', type: 'string', variablesReference: 0 });
        }),
    );

    suite.effect(
        'answers an evaluation with its host value, and refuses one the host threw on',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({ frames: [{ '@type': 'script', '@file': 'art.jsx', '@line': 3 }], evaluations: { 'width * 3': { value: { '@type': 'number', '#value': 12 } }, 'bad()': { error: { '#value': 'not callable', '@line': 5 } } } });
            yield* session.attach();
            yield* session.stopped();
            assert.deepStrictEqual(yield* session.request('evaluate', { frameId: 0, expression: 'width * 3' }), { result: '12', type: 'number', variablesReference: 0 });
            assert.isTrue(yield* session.refused('evaluate', { expression: 'bad()' }));
        }),
    );

    suite.effect(
        'describes an exception stop, and refuses to evaluate there without reaching the host',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            session.control.configure({ frames: [{ '@type': 'script', '@file': 'art.jsx', '@line': 3 }], evaluations: { 'width * 3': { value: { '@type': 'number', '#value': 12 } } } });
            yield* session.attach();
            assert.deepStrictEqual(yield* session.stopped({ error: { '@id': 34, '#value': 'Missing swatch' } }), { reason: 'exception', threadId: 1, text: 'Missing swatch' });
            assert.deepStrictEqual(yield* session.request('exceptionInfo'), { exceptionId: '34', description: 'Missing swatch', breakMode: 'always' });
            assert.isTrue(yield* session.refused('evaluate', { expression: 'width * 3' }));
            assert.isEmpty(session.commands('eval'));
        }),
    );

    suite.effect(
        'follows a renamed engine for prints, threads, and the breakpoints and continue it sends on disconnect',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            yield* session.attach();
            const rename = { '@old': session.target.engine, '@new': 'art-engine' };
            session.control.emit(session.specifier, 'OnESTKEngineName', rename);
            session.control.emit(session.specifier, 'OnESTKPrint', { '@engine': rename['@new'], '#value': 'renamed' });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'console', output: 'renamed' });
            assert.deepStrictEqual(yield* session.request('threads'), { threads: [{ id: 1, name: rename['@new'] }] });
            yield* session.stopped({ '@engine': rename['@new'] });
            yield* session.request('disconnect', { terminateDebuggee: false });
            assert.deepStrictEqual(session.commands('command', 'setBreakpoints'), [
                ['setBreakpoints', session.specifier, { '@engine': rename['@new'], '@flags': 1024, breakpoint: [] }],
                ['command', session.specifier, rename['@new'], 'continue', { shutdown: true }],
            ]);
        }),
    );

    suite.effect(
        'halts a connected engine on terminateDebuggee instead of clearing breakpoints or continuing',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            yield* session.attach();
            yield* session.request('disconnect', { terminateDebuggee: true });
            assert.deepStrictEqual(session.commands('command', 'setBreakpoints'), [['command', session.specifier, session.target.engine, 'halt', { shutdown: true }]]);
        }),
    );

    suite.effect(
        'terminates an attached session when its engine disappears, refusing every later request',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            yield* session.attach();
            session.control.emit(session.specifier, 'OnESTKEngineName', { '@old': session.target.engine, '@new': '' });
            yield* session.event('terminated');
            assert.isTrue(yield* session.refused('threads'));
        }),
    );

    suite.effect.each([
        { command: 'continue', hostCommand: 'continue', stop: 'breakpoint' },
        { command: 'next', hostCommand: 'stepover', stop: 'step' },
        { command: 'pause', hostCommand: 'break', stop: 'pause' },
    ])(
        'relays $command as $hostCommand, drops the exception and variables of the old stop, and reports the next break as $stop',
        Effect.fnUntraced(function* ({ command, hostCommand, stop }) {
            const session = yield* makeSession();
            session.control.configure({ frames: [{ '@type': 'script', '@name': 'draw', '@file': 'draw.jsx', '@line': 4 }], properties: { '': [] } });
            yield* session.attach();
            assert.deepStrictEqual(yield* session.stopped({ error: 'Failed' }), { reason: 'exception', threadId: 1, text: 'Failed' });
            const {
                scopes: [local],
            } = yield* Schema.decodeUnknownEffect(Scopes)(yield* session.request('scopes', { frameId: 0 }));
            yield* session.request(command);
            assert.deepStrictEqual(session.commands('command'), [['command', session.specifier, session.target.engine, hostCommand]]);
            assert.deepStrictEqual([yield* session.refused('exceptionInfo'), yield* session.refused('variables', { variablesReference: local.variablesReference })], [true, true]);
            assert.deepStrictEqual(yield* session.stopped(), { reason: stop, threadId: 1 });
        }),
    );

    suite.effect.each([
        { extension: 'jsx', source: 'var a = 1; var b = 2;\nthrow new Error("marked");', linesStartAt1: true, breakpoint: 2, hostLine: 2, clientLine: 2, stopOnEntry: true },
        { extension: 'ts', source: 'const a: number = 1; const b = 2;\nthrow new Error("marked");', linesStartAt1: false, breakpoint: 1, hostLine: 3, clientLine: 1, stopOnEntry: false },
    ])(
        'launches $extension as ES3 under the client line convention, mapping breakpoints, stops and its failure line',
        Effect.fnUntraced(function* ({ extension, source, linesStartAt1, breakpoint, hostLine, clientLine, stopOnEntry }) {
            const session = yield* makeSession();
            const file = session.path.join(session.folder, `art.${extension}`);
            yield* session.fs.writeFileString(file, source);
            session.control.configure({ active: [{ '@file': file, '@line': hostLine }], frames: [{ '@type': 'script', '@file': file, '@line': hostLine, source }] });
            yield* session.request('initialize', { linesStartAt1 });
            assert.isTrue(
                yield* session.open(
                    'launch',
                    { ...session.target, program: file, stopOnEntry },
                    Effect.gen(function* () {
                        const { breakpoints } = yield* Schema.decodeUnknownEffect(Breakpoints)(yield* session.request('setBreakpoints', { source: { path: file }, breakpoints: [{ line: breakpoint }, { line: 500 }] }));
                        assert.deepStrictEqual(breakpoints.map(Struct.pick(['line', 'verified'])), [
                            { line: clientLine, verified: true },
                            { line: 500, verified: false },
                        ]);
                    }),
                ),
            );
            yield* session.launched;
            const launched = yield* Schema.decodeUnknownEffect(LaunchCall)(session.commands('eval')[0]).pipe(Effect.map(Tuple.get(3)));
            assert.deepStrictEqual([launched.file, launched.debug, launched.breakpoints], [file, stopOnEntry ? 2 : 1, { '@engine': session.target.engine, '@flags': 1024, breakpoint: [{ '@file': file, '@line': hostLine, '@enabled': true }] }]);
            assert.strictEqual(launched.source.split('\n').findIndex((line) => line.includes('marked')) + 1, hostLine);
            assert.throws(() => {
                runEcmaScript(launched.source, 3);
            }, /^marked$/v);
            assert.deepInclude(yield* session.stopped(), { reason: stopOnEntry ? 'entry' : 'breakpoint', threadId: 1 });
            session.control.finish({ error: { '@line': hostLine, '#value': 'marked' } });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'stderr', output: `${file}:${clientLine}:marked\n` });
            assert.deepStrictEqual(yield* session.event('exited'), { exitCode: 1 });
            yield* session.event('terminated');
        }),
    );

    suite.effect(
        'relays a program completion on stdout before its zero exit and termination',
        Effect.fnUntraced(function* () {
            const session = yield* makeSession();
            const file = session.path.join(session.folder, 'print.jsx');
            yield* session.fs.writeFileString(file, '"proof";');
            yield* session.request('initialize');
            yield* session.open('launch', { ...session.target, program: file });
            yield* session.launched;
            session.control.finish({ value: { '@type': 'string', '#value': 'proof' } });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'stdout', output: 'proof\n' });
            assert.deepStrictEqual(yield* session.event('exited'), { exitCode: 0 });
            yield* session.event('terminated');
        }),
    );
});
