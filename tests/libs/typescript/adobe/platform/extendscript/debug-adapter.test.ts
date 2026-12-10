import { createRequire } from 'node:module';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { ExtendScriptDebugSession } from '@rasm/extendscript/debug-adapter';
import { Array, Cause, Context, Deferred, Effect, FileSystem, Function, Layer, Number, Option, Path, Predicate, Queue, Ref, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPECIFIER = 'indesign-20';
const ENGINE = 'main';

// --- [MODELS] --------------------------------------------------------------------------

const fn = <F extends (...args: never[]) => unknown>() => Schema.declare<F>((value): value is F => Predicate.isFunction(value));
const Control = Schema.Struct({
    reset: fn<() => void>(),
    emit: fn<(sender: string, name: string, body: unknown) => boolean>(),
    configure: fn<(settings: unknown) => void>(),
    snapshot: fn<() => unknown>(),
    finish: fn<(result: unknown) => void>(),
    closed: fn<() => Promise<void>>(),
    started: fn<() => Promise<void>>(),
});
const Wire = Schema.fromJsonString(Schema.Unknown);
const Response = Schema.Struct({ type: Schema.Literal('response'), request_seq: Schema.Int, command: Schema.String, success: Schema.Boolean, body: Schema.optionalKey(Schema.Unknown), message: Schema.optionalKey(Schema.String) });
const Event = Schema.Struct({ type: Schema.Literal('event'), event: Schema.String, body: Schema.optionalKey(Schema.Unknown) });
const BreakpointIds = Schema.Struct({ breakpoints: Schema.Array(Schema.Struct({ id: Schema.Int, verified: Schema.Boolean, line: Schema.Int })) });
const Scopes = Schema.Struct({ scopes: Schema.Tuple([Schema.Struct({ name: Schema.String, variablesReference: Schema.Int, expensive: Schema.Boolean }), Schema.Struct({ name: Schema.String, variablesReference: Schema.Int, expensive: Schema.Boolean })]) });
const Variables = Schema.Struct({ variables: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.String, type: Schema.String, evaluateName: Schema.String, variablesReference: Schema.Int, presentationHint: Schema.optionalKey(Schema.Unknown) })) });
const LaunchCall = Schema.Tuple([Schema.Literal('eval'), Schema.String, Schema.String, Schema.Struct({ file: Schema.String, source: Schema.String, debug: Schema.Int, breakpoints: Schema.Unknown })]);

// --- [SERVICES] ------------------------------------------------------------------------

class DebugHost extends Context.Service<DebugHost>()('@rasm/test-extendscript/debug-adapter.test/DebugHost', {
    make: Effect.gen(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* fs.makeTempDirectoryScoped();
        const coreFolder = path.join(folder, 'extension', 'dist', 'core');
        const coreFile = path.join(coreFolder, 'ESDCore.js');
        const protocolFile = path.join(coreFolder, 'ESTK3DebuggingProtocol.js');
        const required = createRequire(import.meta.url);
        yield* fs.makeDirectory(coreFolder, { recursive: true });
        yield* fs.writeFileString(
            coreFile,
            `
let handler;
let resolveClosed;
let resolveRun;
let resolveStarted;
let started;
const calls = [];
const settings = {};
module.exports = {
    settings, calls,
    reset: () => {
        if (handler) throw new Error('connection still registered');
        calls.length = 0;
        resolveRun = undefined;
        resolveClosed = undefined;
        for (const key of Object.keys(settings)) delete settings[key];
        started = new Promise((resolve) => { resolveStarted = resolve; });
    },
    RegisterConnectionHandler: (value) => { handler = value; calls.push(['register']); },
    UnregisterConnectionHandler: (value) => {
        if (handler !== value) throw new Error('wrong connection handler');
        handler = undefined;
        calls.push(['unregister']);
        resolveClosed?.();
    },
    ResolveApplicationSpecifier: (partial) => {
        calls.push(['resolve', partial]);
        return 'indesign-20';
    },
    IsApplicationRunning: (specifier) => {
        calls.push(['running', specifier]);
        return settings.running !== false;
    },
    emit: (sender, name, body) => handler.handleDebugProtocolMessage(1, { sender, body: JSON.stringify({ name, body }) }),
    configure: (value) => Object.assign(settings, value),
    snapshot: () => structuredClone(calls),
    run: () => new Promise((resolve) => { resolveRun = resolve; resolveStarted(); }),
    started: () => started,
    finish: (value) => resolveRun(value),
    closed: () => handler ? new Promise((resolve) => { resolveClosed = resolve; }) : Promise.resolve(),
};
`,
        );
        yield* fs.writeFileString(
            protocolFile,
            `
const core = require('./ESDCore.js');
const { settings, calls } = core;
module.exports = {
    Connect: async (...args) => {
        calls.push(['connect', ...args]);
        return { engines: { engine: [{ '@name': 'other' }, { '@name': 'main' }] } };
    },
    SetBreakpoints: async (...args) => { calls.push(['setBreakpoints', ...args]); },
    GetBreakpoints: async (...args) => {
        calls.push(['getBreakpoints', ...args]);
        return { breakpoints: { breakpoint: settings.active ?? [] } };
    },
    GetOrSetFrame: async (...args) => {
        calls.push(['frame', ...args]);
        return settings.frames[args[3]];
    },
    GetProperties: async (...args) => {
        calls.push(['properties', ...args]);
        return { property: settings.properties[args[2].object] };
    },
    SendDebugCommand: async (...args) => { calls.push(['command', ...args]); },
    Eval: async (...args) => {
        calls.push(['eval', ...args]);
        return args[2].file ? core.run() : settings.evaluations[args[2].source];
    },
    DeliverDirectMessage: (listener, xml) => {
        const { name, body } = JSON.parse(xml);
        listener[name](body);
    },
};
`,
        );
        const control = yield* Effect.acquireRelease(
            Effect.suspend(() => Schema.decodeUnknownEffect(Control)(required(coreFile))),
            () =>
                Effect.sync(() => {
                    Reflect.deleteProperty(required.cache, coreFile);
                    Reflect.deleteProperty(required.cache, protocolFile);
                }),
        );
        return { folder, fs, path, control };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeSession = Effect.fnUntraced(function* () {
    const { folder, fs, path, control } = yield* DebugHost;
    control.reset();
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            vi.stubEnv('EXTENDSCRIPT_DEBUG', folder);
        }),
        () =>
            Effect.sync(() => {
                vi.unstubAllEnvs();
            }),
    );
    const session = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const client = new ExtendScriptDebugSession();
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
            }).pipe(Effect.timeout('3 seconds'), Effect.orDie),
    );
    const next = yield* Ref.make(1);
    const responses = new Map<number, Deferred.Deferred<unknown>>();
    const events = yield* Queue.unbounded<unknown>();
    yield* Effect.acquireRelease(
        Effect.sync(() =>
            session.onDidSendMessage((message) => {
                const wire = Schema.decodeSync(Wire)(Schema.encodeSync(Wire)(message));
                Option.liftPredicate(wire, Schema.is(Response)).pipe(
                    Option.match({
                        onNone: () => {
                            Queue.offerUnsafe(events, wire);
                        },
                        onSome: (reply) =>
                            Option.fromUndefinedOr(responses.get(reply.request_seq)).pipe(
                                Option.match({
                                    onNone: Function.constVoid,
                                    onSome: (pending) => {
                                        Deferred.doneUnsafe(pending, Effect.succeed(reply));
                                        responses.delete(reply.request_seq);
                                    },
                                }),
                            ),
                    }),
                );
            }),
        ),
        (subscription) =>
            Effect.sync(() => {
                subscription.dispose();
            }),
    );
    const send = Effect.fnUntraced(function* (command: string, args: unknown = {}) {
        const seq = yield* Ref.getAndUpdate(next, Number.increment);
        const response = yield* Deferred.make<unknown>();
        responses.set(seq, response);
        const request = { seq, type: 'request', command, arguments: args };
        session.handleMessage(request);
        return { awaitResponse: Deferred.await(response).pipe(Effect.timeout('3 seconds'), Effect.flatMap(Schema.decodeUnknownEffect(Response))) };
    });
    const request = Effect.fnUntraced(function* (command: string, args?: unknown) {
        const response = yield* (yield* send(command, args)).awaitResponse;
        assert.strictEqual(response.command, command);
        assert.isTrue(response.success, response.message);
        return response.body;
    });
    const event = (name: string) =>
        Queue.take(events).pipe(
            Effect.timeout('3 seconds'),
            Effect.flatMap(Schema.decodeUnknownEffect(Event)),
            Effect.map((message) => {
                assert.strictEqual(message.event, name);
                return message.body;
            }),
        );
    return {
        fs,
        path,
        folder,
        control,
        request,
        send,
        event,
        open: Effect.fnUntraced(function* (command: 'attach' | 'launch', args: unknown, configure: Effect.Effect<unknown, Error>) {
            const response = yield* send(command, args);
            yield* event('initialized');
            yield* configure;
            yield* request('configurationDone');
            const body = yield* response.awaitResponse;
            assert.isTrue(body.success, body.message);
        }),
        started: Effect.tryPromise({ try: () => control.started(), catch: (cause) => new Cause.UnknownError(cause) }).pipe(Effect.timeout('3 seconds')),
        calls: () => Schema.Unknown.pipe(Schema.Array, Schema.Array, Schema.decodeUnknownSync)(control.snapshot()),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(DebugHost, DebugHost.make).pipe(Layer.provide(nodeServices)), { excludeTestServices: true })('ExtendScriptDebugSession', (it) => {
    it.effect(
        'attaches to the selected engine, negotiates lines, sends conditional breakpoints, relays stops and inspects live frames',
        Effect.fnUntraced(function* () {
            const { control, request, event, open, calls, send, fs, path, folder } = yield* makeSession();
            const file = path.join(folder, 'art.jsx');
            yield* fs.writeFileString(file, 'var width = 4;\nfunction draw() {}');
            control.configure({
                active: [
                    { '@file': file, '@line': 3 },
                    { '@file': 'unrelated.jsx', '@line': 9 },
                ],
                frames: [
                    { '@type': 'script', '@file': file, '@line': 3, source: 'var width = 4; function draw(hidden) { var inner = hidden; }' },
                    { '@type': 'script', '@name': 'draw', '@file': 'generated.jsx', '@line': 7, source: 'var inner = 8;' },
                    { '@type': 'native', '@name': 'host' },
                ],
                properties: {
                    '': [
                        { '@name': 'width', '@type': 'number', '#value': '4', '@readonly': 'true' },
                        { '@name': 'draw', '@type': 'Function', '#value': 'function draw() {}' },
                        { '@name': 'inner', '@type': 'number', '#value': '8' },
                    ],
                    '$.global': [{ '@name': 'document', '@type': 'Object', '#value': '[Document]' }],
                    '$.global["document"]': [{ '@name': 'name', '@type': 'string', '#value': 'Art' }],
                },
                evaluations: {
                    'width * 3': { value: { '@type': 'number', '#value': 12 } },
                    '$.global["document"]["name"] = ("Draft")': { value: { '@type': 'string', '#value': 'Draft' } },
                    'bad()': { error: { '#value': 'not callable', '@line': 5 } },
                },
            });

            assert.deepStrictEqual(yield* request('initialize', { linesStartAt1: false }), {
                supportsConfigurationDoneRequest: true,
                supportsConditionalBreakpoints: true,
                supportsHitConditionalBreakpoints: true,
                supportsLogPoints: true,
                supportsSetVariable: true,
                supportsExceptionInfoRequest: true,
                supportTerminateDebuggee: true,
                exceptionBreakpointFilters: [{ filter: 'caught', label: 'Caught exceptions', default: false }],
            });

            yield* open('attach', { specifier: 'indesign', engine: ENGINE }, Effect.void);
            assert.deepStrictEqual(yield* request('threads'), { threads: [{ id: 1, name: ENGINE }] });
            assert.deepStrictEqual(calls(), [['register'], ['resolve', 'indesign'], ['running', SPECIFIER], ['connect', SPECIFIER, 60]]);

            const body = yield* request('setBreakpoints', {
                source: { path: file },
                breakpoints: [{ line: 2, condition: 'width > 0', hitCondition: '3', logMessage: 'width={width}' }, { line: 8 }],
            });
            const { breakpoints } = yield* Schema.decodeUnknownEffect(BreakpointIds)(body);
            const hit = yield* Effect.fromOption(Array.head(breakpoints));
            assert.deepStrictEqual(breakpoints.map(Struct.pick(['verified', 'line'])), [
                { verified: true, line: 2 },
                { verified: false, line: 8 },
            ]);
            assert.deepStrictEqual(calls().slice(-2), [
                [
                    'setBreakpoints',
                    SPECIFIER,
                    {
                        '@engine': ENGINE,
                        '@flags': 1024,
                        breakpoint: [
                            { '@file': file, '@line': 3, '@enabled': true, '#value': '(width > 0) && ($.writeln("width=" + (width) + ""), false)', '@hits': 3, '@count': 0 },
                            { '@file': file, '@line': 9, '@enabled': true },
                        ],
                    },
                ],
                ['getBreakpoints', SPECIFIER, ENGINE],
            ]);
            yield* request('setExceptionBreakpoints', { filters: ['caught'] });
            assert.deepStrictEqual(calls().at(-1), [
                'setBreakpoints',
                SPECIFIER,
                {
                    '@engine': ENGINE,
                    '@flags': 0,
                    breakpoint: [
                        { '@file': file, '@line': 3, '@enabled': true, '#value': '(width > 0) && ($.writeln("width=" + (width) + ""), false)', '@hits': 3, '@count': 0 },
                        { '@file': file, '@line': 9, '@enabled': true },
                    ],
                },
            ]);

            control.emit('foreign#main', 'OnESTKPrint', { '@engine': ENGINE, '#value': 'foreign' });
            control.emit(SPECIFIER, 'OnESTKPrint', { '@engine': 'other', '#value': 'other' });
            control.emit(SPECIFIER, 'OnESTKPrint', { '@engine': ENGINE, '#value': 'drawn' });
            assert.deepStrictEqual(yield* event('output'), { category: 'console', output: 'drawn' });

            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': 'other', stack: { frameinfo: 'root' }, error: { '@id': 'foreign', '#value': 'foreign engine' } });
            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': ENGINE, stack: { frameinfo: ['root', 'draw', 'native'] } });
            assert.deepStrictEqual(yield* event('stopped'), { reason: 'breakpoint', threadId: 1, hitBreakpointIds: [hit.id] });
            const trace = yield* request('stackTrace', { startFrame: 1, levels: 1 });
            const frame = yield* Schema.decodeUnknownEffect(Schema.Struct({ stackFrames: Schema.Tuple([Schema.Struct({ id: Schema.Int, name: Schema.String, line: Schema.Int, column: Schema.Int, source: Schema.Struct({ name: Schema.String, sourceReference: Schema.Int }) })]), totalFrames: Schema.Int }))(trace);
            const [generated] = frame.stackFrames;
            assert.deepStrictEqual({ ...generated, source: generated.source.name }, { id: 1, name: 'draw', line: 6, column: 0, source: 'generated.jsx' });
            assert.strictEqual(frame.totalFrames, 3);
            assert.deepStrictEqual(yield* request('source', { sourceReference: generated.source.sourceReference }), { content: 'var inner = 8;' });
            const diskTrace = yield* request('stackTrace', { startFrame: 0, levels: 1 });
            assert.deepStrictEqual(diskTrace, { stackFrames: [{ id: 0, name: '[anonymous]', source: { name: 'art.jsx', path: file, sourceReference: 0 }, line: 2, column: 0 }], totalFrames: 3 });
            const {
                scopes: [script, global],
            } = yield* Schema.decodeUnknownEffect(Scopes)(yield* request('scopes', { frameId: 0 }));
            assert.deepStrictEqual([script.name, script.expensive, global.name, global.expensive], ['Script', false, 'Global', true]);
            assert.deepStrictEqual(yield* request('variables', { variablesReference: script.variablesReference }), {
                variables: [
                    { name: 'width', evaluateName: 'width', value: '4', type: 'number', variablesReference: 0, presentationHint: { attributes: ['readOnly'] } },
                    { name: 'draw', evaluateName: 'draw', value: 'function draw() {}', type: 'Function', variablesReference: 0 },
                ],
            });
            const { variables } = yield* Schema.decodeUnknownEffect(Variables)(yield* request('variables', { variablesReference: global.variablesReference }));
            const document = yield* Effect.fromOption(Array.head(variables));
            assert.deepStrictEqual(variables.map(Struct.pick(['name', 'type', 'value', 'evaluateName'])), [{ name: 'document', type: 'Object', value: '[Document]', evaluateName: '$.global["document"]' }]);
            assert.deepStrictEqual(yield* request('variables', { variablesReference: document.variablesReference }), { variables: [{ name: 'name', evaluateName: '$.global["document"]["name"]', value: 'Art', type: 'string', variablesReference: 0 }] });
            assert.deepStrictEqual(yield* request('setVariable', { variablesReference: document.variablesReference, name: 'name', value: '"Draft"' }), { value: 'Draft', type: 'string', variablesReference: 0 });
            assert.deepStrictEqual(yield* request('evaluate', { frameId: 0, expression: 'width * 3' }), { result: '12', type: 'number', variablesReference: 0 });
            const refused = yield* (yield* send('evaluate', { expression: 'bad()' })).awaitResponse;
            assert.isFalse(refused.success);
            assert.strictEqual(refused.message, 'bad(): not callable: thrown (5)');

            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': ENGINE, stack: { frameinfo: 'root' }, error: { '@id': 34, '#value': 'Missing swatch' } });
            assert.deepStrictEqual(yield* event('stopped'), { reason: 'exception', threadId: 1, text: 'Missing swatch' });
            assert.deepStrictEqual(yield* request('exceptionInfo'), { exceptionId: '34', description: 'Missing swatch', breakMode: 'always' });
            const before = calls().filter(([command]) => command === 'eval');
            const blocked = yield* (yield* send('evaluate', { expression: 'width * 3' })).awaitResponse;
            assert.isFalse(blocked.success);
            assert.match(blocked.message ?? '', /^evaluation at an ExtendScript exception stop, read scopes or exception to preserve the pending throw: unavailable$/u);
            assert.deepStrictEqual(
                calls().filter(([command]) => command === 'eval'),
                before,
            );

            control.emit(SPECIFIER, 'OnESTKEngineName', { '@old': ENGINE, '@new': 'art-engine' });
            control.emit(SPECIFIER, 'OnESTKPrint', { '@engine': 'art-engine', '#value': 'renamed' });
            assert.deepStrictEqual(yield* event('output'), { category: 'console', output: 'renamed' });
            assert.deepStrictEqual(yield* request('threads'), { threads: [{ id: 1, name: 'art-engine' }] });
            yield* request('disconnect', { terminateDebuggee: false });
            assert.deepStrictEqual(
                calls()
                    .filter(([command]) => command === 'command' || command === 'setBreakpoints')
                    .slice(-2),
                [
                    ['setBreakpoints', SPECIFIER, { '@engine': 'art-engine', '@flags': 1024, breakpoint: [] }],
                    ['command', SPECIFIER, 'art-engine', 'continue', { shutdown: true }],
                ],
            );
        }),
    );

    it.effect.each([
        { extension: 'jsx', source: 'var a = 1; var b = 2;\nthrow new Error("marked");', linesStartAt1: true, breakpoint: 2, hostLine: 2, expectedLine: 2, stopOnEntry: true, expectedPrefix: 'var a = 1; var b = 2;\nthrow new Error("marked");' },
        { extension: 'ts', source: 'const a: number = 1; const b = 2;\nthrow new Error("marked");', linesStartAt1: false, breakpoint: 1, hostLine: 3, expectedLine: 1, stopOnEntry: false, expectedPrefix: 'var a = 1;\nvar b = 2;' },
    ])(
        'launches $extension with the client line convention and relays mapped completion errors',
        Effect.fnUntraced(function* ({ extension, source, linesStartAt1, breakpoint, hostLine, expectedLine, stopOnEntry, expectedPrefix }) {
            const { control, fs, path, folder, request, event, open, calls, started } = yield* makeSession();
            const file = path.join(folder, `art.${extension}`);
            yield* fs.writeFileString(file, source);
            control.configure({ active: [{ '@file': file, '@line': hostLine }], frames: [{ '@type': 'script', '@file': file, '@line': hostLine, source }] });
            yield* request('initialize', { linesStartAt1 });
            yield* open(
                'launch',
                { specifier: 'indesign', program: file, engine: ENGINE, stopOnEntry },
                Effect.gen(function* () {
                    const { breakpoints } = yield* Schema.decodeUnknownEffect(BreakpointIds)(yield* request('setBreakpoints', { source: { path: file }, breakpoints: [{ line: breakpoint }, { line: 500 }] }));
                    assert.deepStrictEqual(breakpoints.map(Struct.pick(['line', 'verified'])), [
                        { line: expectedLine, verified: true },
                        { line: 500, verified: false },
                    ]);
                }),
            );
            yield* started;
            const launched = yield* Effect.fromOption(Array.findFirst(calls(), (call) => call[0] === 'eval'));
            const [, specifier, engine, options] = yield* Schema.decodeUnknownEffect(LaunchCall)(launched);
            assert.deepStrictEqual(
                { specifier, engine, file: options.file, debug: options.debug, breakpoints: options.breakpoints },
                {
                    specifier: SPECIFIER,
                    engine: ENGINE,
                    file,
                    debug: stopOnEntry ? 2 : 1,
                    breakpoints: { '@engine': ENGINE, '@flags': 1024, breakpoint: [{ '@file': file, '@line': hostLine, '@enabled': true }] },
                },
            );
            assert.strictEqual(options.source.split('\n').findIndex((line) => line.includes('marked')) + 1, hostLine);
            assert.strictEqual(options.source.includes(': number'), false);
            assert.strictEqual(options.source.startsWith(expectedPrefix), true);
            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': ENGINE, stack: { frameinfo: 'root' } });
            const stopped = yield* event('stopped');
            const decoded = yield* Schema.decodeUnknownEffect(Schema.Struct({ reason: Schema.String, threadId: Schema.Int }))(stopped);
            assert.deepStrictEqual(decoded, { reason: stopOnEntry ? 'entry' : 'breakpoint', threadId: 1 });
            control.finish({ error: { '@line': hostLine, '#value': 'marked' } });
            assert.deepStrictEqual(yield* event('output'), { category: 'stderr', output: `${file}:${expectedLine}:marked\n` });
            assert.deepStrictEqual(yield* event('exited'), { exitCode: 1 });
            yield* event('terminated');
        }),
    );

    it.effect(
        'returns an empty stack page when the requested start equals the total frame count',
        Effect.fnUntraced(function* () {
            const { control, request, event, open, calls } = yield* makeSession();
            control.configure({
                frames: [
                    { '@type': 'script', '@name': 'draw', '@file': 'draw.jsx', '@line': 4 },
                    { '@type': 'native', '@name': 'must not read beyond stack' },
                ],
            });
            yield* request('initialize');
            yield* open('attach', { specifier: 'indesign', engine: ENGINE }, Effect.void);
            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': ENGINE, stack: { frameinfo: 'root' } });
            yield* event('stopped');
            assert.deepStrictEqual(yield* request('stackTrace', { startFrame: 1, levels: 1 }), { stackFrames: [], totalFrames: 1 });
            assert.deepStrictEqual(
                calls().filter(([command]) => command === 'frame'),
                [],
            );
        }),
    );

    it.effect.each([
        { command: 'continue', hostCommand: 'continue', stop: 'breakpoint' },
        { command: 'next', hostCommand: 'stepover', stop: 'step' },
        { command: 'stepIn', hostCommand: 'stepinto', stop: 'step' },
        { command: 'stepOut', hostCommand: 'stepout', stop: 'step' },
        { command: 'pause', hostCommand: 'break', stop: 'pause' },
    ])(
        'relays $command, clears the old stop state and reports the next break as $stop',
        Effect.fnUntraced(function* ({ command, hostCommand, stop }) {
            const { control, request, send, event, open, calls } = yield* makeSession();
            control.configure({ frames: [{ '@type': 'script', '@name': 'draw', '@file': 'draw.jsx', '@line': 4 }], properties: { '': [] } });
            yield* request('initialize');
            yield* open('attach', { specifier: 'indesign', engine: ENGINE }, Effect.void);
            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': ENGINE, stack: { frameinfo: 'root' }, error: 'Failed' });
            assert.deepStrictEqual(yield* event('stopped'), { reason: 'exception', threadId: 1, text: 'Failed' });
            const {
                scopes: [local],
            } = yield* Schema.decodeUnknownEffect(Scopes)(yield* request('scopes', { frameId: 0 }));
            yield* request(command);
            assert.deepStrictEqual(calls().at(-1), ['command', SPECIFIER, ENGINE, hostCommand]);
            const noException = yield* (yield* send('exceptionInfo')).awaitResponse;
            assert.isFalse(noException.success);
            assert.strictEqual(noException.message, 'exception at stop: unavailable');
            const stale = yield* (yield* send('variables', { variablesReference: local.variablesReference })).awaitResponse;
            assert.isFalse(stale.success);
            assert.strictEqual(stale.message, `variables reference ${local.variablesReference} at stop: unavailable`);
            control.emit(SPECIFIER, 'OnESTKBreak', { '@engine': ENGINE, stack: { frameinfo: 'root' } });
            assert.deepStrictEqual(yield* event('stopped'), { reason: stop, threadId: 1 });
        }),
    );

    it.effect(
        'relays a successful program completion on stdout before its zero exit and termination',
        Effect.fnUntraced(function* () {
            const { control, fs, path, folder, request, event, open, started } = yield* makeSession();
            const file = path.join(folder, 'print.jsx');
            yield* fs.writeFileString(file, '"proof";');
            yield* request('initialize');
            yield* open('launch', { specifier: 'indesign', program: file, engine: ENGINE }, Effect.void);
            yield* started;
            control.finish({ value: { '@type': 'string', '#value': 'proof' } });
            assert.deepStrictEqual(yield* event('output'), { category: 'stdout', output: 'proof\n' });
            assert.deepStrictEqual(yield* event('exited'), { exitCode: 0 });
            yield* event('terminated');
        }),
    );

    it.effect(
        'terminates an attached session if the engine disappears',
        Effect.fnUntraced(function* () {
            const { control, request, send, event, open } = yield* makeSession();
            yield* request('initialize');
            yield* open('attach', { specifier: 'indesign', engine: ENGINE }, Effect.void);
            control.emit(SPECIFIER, 'OnESTKEngineName', { '@old': ENGINE, '@new': '' });
            yield* event('terminated');
            const failed = yield* (yield* send('threads')).awaitResponse;
            assert.isFalse(failed.success);
            assert.strictEqual(failed.message, 'ExtendScript engine for session: unavailable');
        }),
    );

    it.effect(
        'halts a connected engine on terminateDebuggee instead of clearing breakpoints or continuing',
        Effect.fnUntraced(function* () {
            const { request, open, calls } = yield* makeSession();
            yield* request('initialize');
            yield* open('attach', { specifier: 'indesign', engine: ENGINE }, Effect.void);
            yield* request('disconnect', { terminateDebuggee: true });
            assert.deepStrictEqual(
                calls().filter(([command]) => command === 'command' || command === 'setBreakpoints'),
                [['command', SPECIFIER, ENGINE, 'halt', { shutdown: true }]],
            );
        }),
    );
});
