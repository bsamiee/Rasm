import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ExtendScriptDebugAdapter } from '@rasm/extendscript/debug-adapter';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import type { DebugProtocol } from '@vscode/debugprotocol';
import { Array, Deferred, Effect, FileSystem, Number, Option, Path, Queue, Ref, Schema, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { vi } from 'vitest';
import { FakeExtendScriptDebugger } from '#/fake-extendscript-debugger';

// --- [VALUES] --------------------------------------------------------------------------

const CORE = 'fake-extendscript-debugger';
const TARGET = { specifier: 'indesign', engine: 'main' };

// --- [TYPES] ---------------------------------------------------------------------------

const Response = Schema.Struct({ type: Schema.Literal('response'), request_seq: Schema.Int, success: Schema.Boolean, body: Schema.optionalKey(Schema.Unknown), message: Schema.optionalKey(Schema.String) });
const Message = Schema.Union([Response, Schema.Struct({ type: Schema.Literal('event'), event: Schema.String, body: Schema.optionalKey(Schema.Unknown) })]).pipe(Schema.toTaggedUnion('type'));
const Breakpoints = Schema.Struct({ breakpoints: Schema.Array(Schema.Struct({ id: Schema.Int, verified: Schema.Boolean, line: Schema.Int, message: Schema.optionalKey(Schema.String) })) });
const Scope = Schema.Struct({ name: Schema.String, variablesReference: Schema.Int, expensive: Schema.Boolean });
const Scopes = Schema.Struct({ scopes: Schema.Tuple([Scope, Scope]) });
const Variable = Schema.Struct({ name: Schema.String, value: Schema.String, type: Schema.String, evaluateName: Schema.String, variablesReference: Schema.Int, presentationHint: Schema.optionalKey(Schema.Unknown) });
const Variables = Schema.Struct({ variables: Schema.Array(Variable) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readMessage = Schema.decodeUnknownSync(Schema.fromJsonString(Message));
const writeMessage = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const openSession = Effect.fnUntraced(function* (settings: ConstructorParameters<typeof FakeExtendScriptDebugger>[0] = {}) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const extensionFolder = yield* temporaryFolder({ 'extension/dist/core/ESDCore.js': `module.exports = globalThis['${CORE}'];` });
    const host = new FakeExtendScriptDebugger(settings);
    vi.stubGlobal(CORE, host);
    const adapter = new ExtendScriptDebugAdapter({ extensionFolder });
    adapter.setRunAsServer(true);
    const next = yield* Ref.make(1);
    const responses = new Map<number, Deferred.Deferred<typeof Response.Type>>();
    const events = yield* Queue.unbounded<{ readonly event: string; readonly body?: unknown }>();
    adapter.onDidSendMessage((message) => {
        Message.match(readMessage(writeMessage(message)), { event: (sent) => Queue.offerUnsafe(events, sent), response: (sent) => Option.exists(Option.fromUndefinedOr(responses.get(sent.request_seq)), (response) => Deferred.doneUnsafe(response, Effect.succeed(sent))) });
    });
    const send = Effect.fnUntraced(function* (command: string, args: unknown = {}) {
        const seq = yield* Ref.getAndUpdate(next, Number.increment);
        const response = yield* Deferred.make<typeof Response.Type>();
        responses.set(seq, response);
        const message: DebugProtocol.Request = { seq, type: 'request', command, arguments: args };
        adapter.handleMessage(message);
        return response;
    });
    const request = Effect.fnUntraced(function* (command: string, args?: unknown) {
        const { success, message, body } = yield* Deferred.await(yield* send(command, args));
        assert.isTrue(success, message);
        return body;
    });
    yield* Effect.addFinalizer(() =>
        Effect.promise(() => {
            adapter.shutdown();
            return host.closed.promise;
        }),
    );
    const event = (name: string) =>
        Effect.map(Queue.take(events), (sent) => {
            assert.strictEqual(sent.event, name);
            return sent.body;
        });
    const open = Effect.fnUntraced(function* (command: 'attach' | 'launch', args: object = {}, configure: Effect.Effect<unknown, Error> = Effect.void) {
        const response = Deferred.await(yield* send(command, { ...TARGET, ...args }));
        const configured = event('initialized').pipe(Effect.andThen(configure), Effect.andThen(request('configurationDone')), Effect.andThen(response));
        return yield* Effect.raceFirst(response, configured);
    });
    const file = path.join(extensionFolder, 'R&D art.jsx');
    return {
        fs,
        path,
        host,
        file,
        request,
        event,
        open,
        refusal: (command: string, args?: unknown) =>
            Effect.map(Effect.flatMap(send(command, args), Deferred.await), ({ success, message }) => {
                assert.isFalse(success);
                return message;
            }),
        attach: (linesStartAt1 = true) => Effect.andThen(request('initialize', { linesStartAt1 }), open('attach')),
        stopped: (failure?: Parameters<typeof host.stop>[0]) =>
            Effect.andThen(
                Effect.sync(() => {
                    host.stop(failure);
                }),
                event('stopped'),
            ),
        setBreakpoints: (breakpoints: readonly object[], source = file) => Effect.flatMap(request('setBreakpoints', { source: { path: source }, breakpoints }), Schema.decodeUnknownEffect(Breakpoints)),
        scopes: (frameId = 0) => Effect.map(Effect.flatMap(request('scopes', { frameId }), Schema.decodeUnknownEffect(Scopes)), Struct.get('scopes')),
        variables: ({ variablesReference }: { readonly variablesReference: number }) => Effect.map(Effect.flatMap(request('variables', { variablesReference }), Schema.decodeUnknownEffect(Variables)), Struct.get('variables')),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('ExtendScriptDebugAdapter', (suite) => {
    suite.effect(
        'attaches to the named engine of a running application as the one thread',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ engines: ['other', 'main'] });
            yield* session.attach();
            assert.deepStrictEqual(yield* session.request('threads'), { threads: [{ id: 1, name: 'main' }] });
        }),
    );

    suite.effect.each([
        { refusal: 'an application the machine lacks, naming those it has', settings: {}, request: { specifier: 'photoshop' }, expected: /No application matching photoshop, candidates: indesign-20\.064 and illustrator-30\.064/v },
        { refusal: 'an application that is not running', settings: { running: false }, request: {}, expected: /running instance of indesign-20\.064: unavailable/v },
        { refusal: 'an engine the application lacks', settings: { engines: ['main', 'art'] }, request: { engine: 'absent' }, expected: /No engine of indesign-20\.064 matching absent, candidates: main and art/v },
    ])(
        'refuses to attach to $refusal',
        Effect.fnUntraced(function* ({ settings, request, expected }) {
            const session = yield* openSession(settings);
            yield* session.request('initialize');
            const { success, message = '' } = yield* session.open('attach', request);
            assert.isFalse(success);
            assert.match(message, expected);
        }),
    );

    suite.effect(
        'reports the stop an engine is already held at when the client attaches',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({
                stopped: true,
                frames: [
                    { file: 'art.jsx', line: 3, name: 'draw' },
                    { file: 'art.jsx', line: 9 },
                ],
            });
            yield* session.attach();
            assert.deepStrictEqual(yield* session.event('stopped'), { reason: 'breakpoint', threadId: 1 });
            assert.deepInclude(yield* session.request('stackTrace', { startFrame: 2 }), { totalFrames: 2 });
        }),
    );

    suite.effect(
        'sends each breakpoint at the host line of the next statement for zero-based client lines, and says why one stays unverified',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ refusedLines: [9] });
            yield* session.fs.writeFileString(session.file, '// plate\n\nvar ink = 1;\nfunction draw() {\n    ink++;\n}\n\n\ndraw();\n');
            yield* session.attach(false);
            yield* session.setBreakpoints([{ line: 4 }], 'other.jsx');
            const { breakpoints } = yield* session.setBreakpoints([{ line: 0, hitCondition: '3' }, { line: 3 }, { line: 6 }, { line: 9 }]);
            assert.deepStrictEqual(
                breakpoints.map(({ verified, line, message }) => [verified, line, message]),
                [
                    [true, 2, undefined],
                    [true, 4, undefined],
                    [false, 8, 'The engine holds no breakpoint at this line'],
                    [false, 9, 'No statement starts at or after this line'],
                ],
            );
            assert.deepStrictEqual(yield* session.request('breakpointLocations', { source: { path: session.file }, line: 1, endLine: 6 }), { breakpoints: [{ line: 2 }, { line: 4 }] });
            assert.deepStrictEqual(
                session.host.breakpoints.map(({ attributes: { file, line, hits } }) => [decodeURI(file ?? ''), line, hits]),
                [
                    ['other.jsx', '5', undefined],
                    [session.file, '3', '3'],
                    [session.file, '5', undefined],
                    [session.file, '9', undefined],
                ],
            );
        }),
    );

    suite.effect.each([
        { width: 4, logs: ['width=4 ]]>'] },
        { width: 0, logs: [] },
    ])(
        'compiles a conditional log point to an ExtendScript condition that logs at width $width as $logs and never stops',
        Effect.fnUntraced(function* ({ width, logs }) {
            const session = yield* openSession();
            yield* session.attach();
            yield* session.setBreakpoints([{ line: 2, condition: 'width > 0', logMessage: 'width={width} ]]>' }]);
            const condition = yield* Effect.fromOption(Option.map(Array.head(session.host.breakpoints), Xml.text));
            const writeln = vi.fn<(line: string) => void>();
            assert.isFalse(runEcmaScript(condition, 3, { width, $: { writeln } }));
            assert.deepStrictEqual(writeln.mock.calls.flat(), logs);
        }),
    );

    suite.effect(
        'leaves caught exceptions running until the client selects that filter, through every resume and after it disconnects',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3 }] });
            yield* session.attach();
            yield* session.setBreakpoints([{ line: 2 }]);
            const ignored = 1024;
            assert.strictEqual(session.host.flags, ignored);
            yield* session.stopped();
            yield* session.request('next');
            assert.strictEqual(session.host.flags, ignored);
            yield* session.request('setExceptionBreakpoints', { filters: ['caught'] });
            yield* session.stopped();
            yield* session.request('continue');
            assert.strictEqual(session.host.flags, 0);
            yield* session.stopped();
            yield* session.request('disconnect');
            assert.strictEqual(session.host.flags, ignored);
        }),
    );

    suite.effect(
        'relays prints as written and stops of its own engine in its own application alone',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3 }] });
            yield* session.attach();
            session.host.emit('<print engine="main">foreign</print>', 'illustrator-30#estk');
            session.host.emit('<print engine="other">other</print>');
            session.host.emit('<print engine="main">  1.50 &lt; a &amp; b\n</print>');
            session.host.emit('<print engine="main">\n</print>');
            assert.deepStrictEqual(yield* session.event('output'), { category: 'console', output: '  1.50 < a & b\n' });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'console', output: '\n' });
            session.host.stop({ engine: 'other' });
            assert.deepStrictEqual(yield* session.stopped(), { reason: 'breakpoint', threadId: 1 });
        }),
    );

    suite.effect(
        'reports the breakpoint a stop hit by its id, and lists its frame, scopes and locals with one command to the host',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3, name: 'draw' }], properties: { '': { width: { type: 'number', value: '4' } } } });
            yield* session.attach();
            const { breakpoints } = yield* session.setBreakpoints([{ line: 2 }, { line: 3 }], 'art.jsx');
            const commandCount = session.host.commands.length;
            assert.deepStrictEqual(yield* session.stopped(), { reason: 'breakpoint', threadId: 1, hitBreakpointIds: breakpoints.slice(1).map(Struct.get('id')) });
            yield* session.request('stackTrace');
            const [local] = yield* session.scopes();
            assert.strictEqual(local.name, 'Local');
            assert.deepStrictEqual((yield* session.variables(local)).map(Struct.pick(['name', 'value'])), [
                { name: 'this', value: '[receiver of frame 0]' },
                { name: 'width', value: '4' },
            ]);
            assert.deepStrictEqual(
                session.host.commands.slice(commandCount).map(({ name }) => name),
                ['get-properties'],
            );
        }),
    );

    suite.effect(
        'pages stack frames, serving a frame of no file through its source reference, a file frame at its client line and a compiled one without a source',
        Effect.fnUntraced(function* () {
            const session = yield* openSession();
            session.host.frames = [
                { file: session.file, line: 3, source: 'draw();' },
                { file: 'generated.jsx', line: 7, name: 'draw', source: 'var inner = 8;' },
                { file: '', line: 0, type: 'compiled' },
            ];
            yield* session.fs.writeFileString(session.file, 'draw();');
            yield* session.attach(false);
            yield* session.stopped();
            const page = yield* Effect.flatMap(
                session.request('stackTrace', { startFrame: 1, levels: 1 }),
                Schema.decodeUnknownEffect(Schema.Struct({ stackFrames: Schema.Tuple([Schema.Struct({ name: Schema.String, line: Schema.Int, source: Schema.Struct({ name: Schema.String, sourceReference: Schema.Int }) })]), totalFrames: Schema.Int })),
            );
            const [generated] = page.stackFrames;
            assert.deepStrictEqual([generated.name, generated.line, generated.source.name, page.totalFrames], ['draw', 6, 'generated.jsx', 3]);
            assert.deepStrictEqual(yield* session.request('source', { sourceReference: generated.source.sourceReference }), { content: 'var inner = 8;' });
            assert.deepStrictEqual(yield* session.request('stackTrace', { startFrame: 0, levels: 1 }), { stackFrames: [{ id: 0, name: '[anonymous]', source: { name: session.path.basename(session.file), path: session.file, sourceReference: 0 }, line: 2, column: 0 }], totalFrames: 3 });
            assert.deepStrictEqual(yield* session.request('stackTrace', { startFrame: 2 }), { stackFrames: [{ id: 2, name: '[compiled]', line: 0, column: 0 }], totalFrames: 3 });
        }),
    );

    suite.effect(
        'lists the top-level bindings the frame source declares as its script scope, read-only ones marked, leaving out those inside its functions',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({
                frames: [{ file: 'art.jsx', line: 3, source: 'var width = 4; function draw(hidden) { var inner = hidden; }' }],
                properties: { '': { width: { type: 'number', value: '4', readonly: true }, draw: { type: 'Function', value: 'function draw() {}' }, inner: { type: 'number', value: '8' } } },
            });
            yield* session.attach();
            yield* session.stopped();
            const [script, global] = yield* session.scopes();
            assert.deepStrictEqual([script.name, script.expensive, global.expensive], ['Script', false, true]);
            assert.deepStrictEqual(yield* session.variables(script), [
                { name: 'width', evaluateName: 'width', value: '4', type: 'number', variablesReference: 0, presentationHint: { attributes: ['readOnly'] } },
                { name: 'draw', evaluateName: 'draw', value: 'function draw() {}', type: 'Function', variablesReference: 0 },
            ]);
        }),
    );

    suite.effect(
        'expands a member of any name by the path that evaluates to it, and sets a member and an expression through theirs',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({
                frames: [{ file: 'art.jsx', line: 3 }],
                properties: { '$.global': { 'a "<&> b': { type: 'Object', value: '[Document]' } }, [String.raw`$.global["a \"<&> b"]`]: { name: { type: 'string', value: 'page \u{18} of 1.50' } } },
                evaluations: { [String.raw`$.global["a \"<&> b"]["name"] = ("Draft")`]: { type: 'string', value: 'Draft' }, 'app.name = (2)': { type: 'number', value: '2' } },
            });
            yield* session.request('initialize', { supportsInvalidatedEvent: true });
            yield* session.open('attach');
            yield* session.stopped();
            const [, global] = yield* session.scopes();
            const document = yield* Effect.fromOption(Array.head(yield* session.variables(global)));
            assert.strictEqual(document.evaluateName, String.raw`$.global["a \"<&> b"]`);
            assert.deepStrictEqual(yield* session.variables(document), [{ name: 'name', evaluateName: String.raw`$.global["a \"<&> b"]["name"]`, value: 'page \u{2418} of 1.50', type: 'string', variablesReference: 0 }]);
            assert.deepStrictEqual(yield* session.request('setVariable', { variablesReference: document.variablesReference, name: 'name', value: '"Draft"' }), { value: 'Draft', type: 'string', variablesReference: 0 });
            assert.deepStrictEqual(yield* session.event('invalidated'), { areas: ['variables'] });
            assert.deepStrictEqual(yield* session.request('setExpression', { expression: 'app.name', value: '2', frameId: 0 }), { value: '2', type: 'number', variablesReference: 0 });
        }),
    );

    suite.effect.each([
        { text: 'wid', column: 4, targets: ['width'], start: 0, length: 3 },
        { text: 'alert(app.do + 1)', column: 13, targets: ['documents', 'doScript'], start: 10, length: 2 },
    ])(
        'completes $text at column $column to $targets while a stop is held',
        Effect.fnUntraced(function* ({ text, column, targets, start, length }) {
            const object = { type: 'Object', value: '' };
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3, name: 'draw' }], properties: { '': { width: object, height: object }, '$.global': { width: object, 'wid th': object }, app: { documents: object, doScript: object, name: object } } });
            yield* session.attach();
            yield* session.stopped();
            assert.deepStrictEqual(yield* session.request('completions', { text, column, frameId: 0 }), { targets: targets.map((label) => ({ label, start, length })) });
        }),
    );

    suite.effect(
        'reads the locals of the frame asked for, the receiver of the top frame alone, and selects a frame only where another is selected',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({
                frames: [
                    { file: 'art.jsx', line: 3, name: 'inner' },
                    { file: 'art.jsx', line: 9, name: 'outer' },
                ],
                properties: { '0:': { depth: { type: 'number', value: '2' } }, '1:': { depth: { type: 'number', value: '1' } } },
            });
            yield* session.attach();
            yield* session.stopped();
            const [[inner], [outer]] = yield* Effect.all([session.scopes(0), session.scopes(1)]);
            const variables = yield* Effect.forEach([outer, outer, inner], (scope) =>
                Effect.map(
                    session.variables(scope),
                    Array.map(({ name, value }) => `${name}=${value}`),
                ),
            );
            assert.deepStrictEqual(variables, [['depth=1'], ['depth=1'], ['this=[receiver of frame 0]', 'depth=2']]);
            assert.deepStrictEqual(
                session.host.sent('set-frame').map(({ attributes }) => attributes['frame']),
                ['1', '0'],
            );
        }),
    );

    suite.effect(
        'answers an evaluation with its host value, and refuses one the host threw on or cannot resolve with the reason it gave',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3 }], evaluations: { 'width < 3 && "]]>"': { type: 'string', value: ' ]]>\n' }, 'bad()': { error: 'bad < 1 is not a function', line: 5 } } });
            yield* session.attach();
            yield* session.stopped();
            assert.deepStrictEqual(yield* session.request('evaluate', { frameId: 0, expression: 'width < 3 && "]]>"' }), { result: ' ]]>\n', type: 'string', variablesReference: 0 });
            assert.match((yield* session.refusal('evaluate', { expression: 'bad()' })) ?? '', /bad < 1 is not a function.*5/v);
            assert.match((yield* session.refusal('evaluate', { expression: 'absent' })) ?? '', /Cannot resolve reference$/v);
        }),
    );

    suite.effect(
        'describes an exception stop, and refuses to evaluate there without reaching the host',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3 }], evaluations: { 'width * 3': { type: 'number', value: '12' } } });
            yield* session.attach();
            assert.deepStrictEqual(yield* session.stopped({ id: 34, error: 'Missing <swatch>' }), { reason: 'exception', threadId: 1, text: 'Missing <swatch>' });
            assert.deepStrictEqual(yield* session.request('exceptionInfo'), { exceptionId: '34', description: 'Missing <swatch>', breakMode: 'always' });
            assert.match((yield* session.refusal('evaluate', { expression: 'width * 3' })) ?? '', /exception stop/v);
            assert.isEmpty(session.host.sent('eval'));
        }),
    );

    suite.effect(
        'follows a renamed engine for prints, threads, and the breakpoints and continue it sends on disconnect',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: 3 }] });
            yield* session.attach();
            yield* session.setBreakpoints([{ line: 2 }]);
            session.host.emit('<engine-name old="main" new="art-engine"/>');
            session.host.emit('<print engine="art-engine">renamed</print>');
            assert.deepStrictEqual(yield* session.event('output'), { category: 'console', output: 'renamed' });
            assert.deepStrictEqual(yield* session.request('threads'), { threads: [{ id: 1, name: 'art-engine' }] });
            yield* session.stopped({ engine: 'art-engine' });
            yield* session.request('disconnect', { terminateDebuggee: false });
            assert.isEmpty(session.host.breakpoints);
            assert.deepStrictEqual(session.host.sent('continue'), [{ name: 'continue', attributes: { engine: 'art-engine', flags: '1024', shutdown: 'true' } }]);
        }),
    );

    suite.effect(
        'halts the engine on terminateDebuggee, leaving no breakpoint behind to hold a later script',
        Effect.fnUntraced(function* () {
            const session = yield* openSession();
            yield* session.attach();
            yield* session.setBreakpoints([{ line: 2 }]);
            yield* session.request('disconnect', { terminateDebuggee: true });
            assert.isEmpty(session.host.breakpoints);
            assert.lengthOf(session.host.sent('halt'), 1);
            assert.isEmpty(session.host.sent('continue'));
        }),
    );

    suite.effect(
        'terminates an attached session when its engine disappears, refusing every later request',
        Effect.fnUntraced(function* () {
            const session = yield* openSession();
            yield* session.attach();
            session.host.emit('<engine-name old="main" new=""/>');
            yield* session.event('terminated');
            assert.match((yield* session.refusal('threads')) ?? '', /ExtendScript engine for session: unavailable/v);
        }),
    );

    suite.effect.each([
        { command: 'continue', hostCommand: 'continue', stop: 'breakpoint' },
        { command: 'next', hostCommand: 'stepover', stop: 'step' },
        { command: 'pause', hostCommand: 'break', stop: 'pause' },
    ])(
        'relays $command as $hostCommand, drops the exception and variables of the old stop, and reports the next break as $stop',
        Effect.fnUntraced(function* ({ command, hostCommand, stop }) {
            const session = yield* openSession({ frames: [{ file: 'draw.jsx', line: 4, name: 'draw' }], properties: { '': {} } });
            yield* session.attach();
            yield* session.stopped({ error: 'Failed' });
            const [{ variablesReference }] = yield* session.scopes();
            yield* session.request(command);
            assert.lengthOf(session.host.sent(hostCommand), 1);
            assert.match((yield* session.refusal('exceptionInfo')) ?? '', /exception at stop: unavailable/v);
            assert.match((yield* session.refusal('variables', { variablesReference })) ?? '', /variables reference \d+ at stop: unavailable/v);
            assert.deepStrictEqual(yield* session.stopped(), { reason: stop, threadId: 1 });
        }),
    );

    suite.effect.each([
        { extension: 'jsx', source: 'var a = 1; var b = 2;\nthrow new Error("marked");', linesStartAt1: true, breakpoint: 2, hostLine: 2, clientLine: 2, stopOnEntry: true },
        { extension: 'ts', source: 'const a: number = 1; const b = 2;\nthrow new Error("marked");', linesStartAt1: false, breakpoint: 1, hostLine: 3, clientLine: 1, stopOnEntry: false },
    ])(
        'launches $extension as ES3 under the client line convention, mapping breakpoints, stops and its failure line',
        Effect.fnUntraced(function* ({ extension, source, linesStartAt1, breakpoint, hostLine, clientLine, stopOnEntry }) {
            const session = yield* openSession({ frames: [{ file: 'art.jsx', line: hostLine }] });
            const program = session.file.replace('jsx', extension);
            yield* session.fs.writeFileString(program, source);
            yield* session.request('initialize', { linesStartAt1 });
            const { success } = yield* session.open(
                'launch',
                { program, stopOnEntry },
                Effect.map(session.setBreakpoints([{ line: breakpoint }, { line: 500 }], program), ({ breakpoints }) => {
                    assert.deepStrictEqual(breakpoints.map(Struct.pick(['line', 'verified'])), [
                        { line: clientLine, verified: true },
                        { line: 500, verified: false },
                    ]);
                }),
            );
            assert.isTrue(success);
            const launch = yield* Effect.promise(() => session.host.launched.promise);
            assert.deepStrictEqual([decodeURI(launch.file), launch.debug], [program, stopOnEntry ? 2 : 1]);
            assert.deepStrictEqual(
                session.host.breakpoints.map(({ attributes }) => attributes['line']),
                [`${hostLine}`],
            );
            assert.strictEqual(launch.source.split('\n').findIndex((line) => line.includes('marked')) + 1, hostLine);
            assert.throws(() => {
                runEcmaScript(launch.source, 3);
            }, /^marked$/v);
            assert.deepInclude(yield* session.stopped(), { reason: stopOnEntry ? 'entry' : 'breakpoint', threadId: 1 });
            session.host.finished.resolve({ error: 'marked', file: encodeURI(program), line: hostLine });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'stderr', output: `${program}:${clientLine}:marked\n` });
            assert.deepStrictEqual(yield* session.event('exited'), { exitCode: 1 });
            yield* session.event('terminated');
        }),
    );

    suite.effect(
        'hands the host the include and engine directives of a TypeScript program, its throw still at its own line',
        Effect.fnUntraced(function* () {
            const session = yield* openSession();
            const program = session.file.replace('jsx', 'ts');
            yield* session.fs.writeFileString(program, '//@include "ink.jsxinc"\n//@targetengine "main"\n// \u{200C} plate\nconst a: number = 1; const b = 2;\nthrow new Error("marked");');
            yield* session.request('initialize');
            yield* session.open('launch', { program });
            const { source } = yield* Effect.promise(() => session.host.launched.promise);
            assert.match(source, /^\/\/@include "ink\.jsxinc"\n\/\/@targetengine "main"\n/v);
            session.host.finished.resolve({ error: 'marked', file: encodeURI(program), line: source.split('\n').findIndex((line) => line.includes('marked')) + 1 });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'stderr', output: `${program}:5:marked\n` });
        }),
    );

    suite.effect(
        'refuses a program Adobe cannot parse at its own line, before it reaches the application',
        Effect.fnUntraced(function* () {
            const session = yield* openSession({ syntaxError: { errorText: 'Illegal use of reserved word', line: 3, col1: 0, col2: 5 } });
            const program = session.file.replace('jsx', 'ts');
            yield* session.fs.writeFileString(program, 'const a = 1; const b = 2;\ndraw();');
            yield* session.request('initialize');
            assert.match((yield* session.refusal('launch', { ...TARGET, program })) ?? '', /Illegal use of reserved word: thrown \(2\)/v);
            assert.isEmpty(session.host.commands);
        }),
    );

    suite.effect(
        'names the included file a launched script failed in, at its own line',
        Effect.fnUntraced(function* () {
            const session = yield* openSession();
            const program = session.file.replace('jsx', 'ts');
            yield* Effect.all([session.fs.writeFileString(program, 'const a = 1; const b = 2;\n$.evalFile(library);'), session.fs.writeFileString(session.file, 'fail();')]);
            yield* session.request('initialize');
            yield* session.open('launch', { program });
            session.host.finished.resolve({ error: 'fail is undefined', file: encodeURI(session.file), line: 1 });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'stderr', output: `${session.file}:1:fail is undefined\n` });
            assert.deepStrictEqual(yield* session.event('exited'), { exitCode: 1 });
        }),
    );

    suite.effect(
        'relays a program completion on stdout after what it printed, before its zero exit and termination',
        Effect.fnUntraced(function* () {
            const session = yield* openSession();
            yield* session.fs.writeFileString(session.file, '"proof";');
            yield* session.request('initialize');
            yield* session.open('launch', { program: session.file });
            yield* Effect.promise(() => session.host.launched.promise);
            session.host.emit('<print engine="main">drawn\n</print>');
            session.host.finished.resolve({ type: 'string', value: 'proof' });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'console', output: 'drawn\n' });
            assert.deepStrictEqual(yield* session.event('output'), { category: 'stdout', output: 'proof\n' });
            assert.deepStrictEqual(yield* session.event('exited'), { exitCode: 0 });
            yield* session.event('terminated');
        }),
    );
});
