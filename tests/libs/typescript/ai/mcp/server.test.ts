import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Duration, Effect, Fiber, Layer, Option, Queue, Ref, Schema, Stream, Struct } from 'effect';
import { McpProtocol, McpSchema, McpServer, Tool, Toolkit } from 'effect/ai';
import { HttpRouter, HttpServer } from 'effect/http';
import { Host } from 'effect/net';
import { TestClock } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.Struct({ call: Schema.Int, tool: Schema.String });
const Early = Schema.fromJsonString(Schema.Struct({ early: Schema.Struct({ ...Call.fields, ended: Schema.Json }), pending: Schema.Array(Call).pipe(Schema.optionalKey) }));
const Pending = Schema.fromJsonString(Schema.Struct({ pending: Schema.Array(Call) }));
const Finished = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ finished: Schema.Struct({ ...Call.fields, isError: Schema.optionalKey(Schema.Boolean), text: Schema.Array(Schema.String).pipe(Schema.optionalKey), interrupted: Schema.optionalKey(Schema.Boolean) }) })) }));
const Jobs = Toolkit.make(Tool.make('work', { success: Schema.String }), Tool.make('await_work', { success: Schema.String }));
const Reserved = Toolkit.make(
    Tool.make('input_reserved', { parameters: Schema.Struct({ handle: Schema.String }), success: Schema.String }),
    Tool.make('output_reserved', { success: Schema.Struct({ notices: Schema.Array(Schema.String) }) }),
    Tool.make('admitted', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String }),
);
const Selection = Context.Reference<string>('test/mcp/selection', { defaultValue: () => 'unselected' });
const Counter = Context.Reference<number>('test/mcp/counter', { defaultValue: () => 0 });
class Notice extends Schema.Opaque<Notice>()(Schema.Struct({ value: Schema.String, key: Schema.optionalKey(Schema.String), target: Schema.optionalKey(Schema.String), increment: Schema.optionalKey(Schema.Boolean) })) {}
const Leading = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.String), dropped: Schema.optionalKey(Schema.Int) }));
const NoticeTools = Toolkit.make(
    Tool.make('select', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String, dependencies: [ServerHandle] }),
    Tool.make('read_selection', { success: Schema.String, dependencies: [ServerHandle] }),
    Tool.make('read_counter', { success: Schema.Int, dependencies: [ServerHandle] }),
    Tool.make('hold_selection', { parameters: Schema.Struct({ next: Schema.optionalKey(Schema.String) }), success: Schema.String, dependencies: [ServerHandle] }),
);
const Instructed = Schema.Struct({ result: Schema.Struct({ instructions: Schema.String }) });
const Problem = Schema.Struct({ type: Schema.Literal('about:blank'), status: Schema.Literal(403), title: Schema.Literal('Forbidden') });
const OriginRefused = Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Null, error: Schema.Struct({ code: Schema.Literal(-32_600), message: Schema.String }) });
const ProgressTool = Toolkit.make(Tool.make('calculation', { success: Schema.String }));
const Toggled = Toolkit.make(Tool.make('toggled', { success: Schema.String }));
const Progress = Schema.Struct({ method: Schema.Literal(McpSchema.ProgressNotification._tag), params: McpSchema.ProgressNotification.payloadSchema.mapFields(Struct.pick(['progressToken', 'progress', 'total'])) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readAnswer = Schema.decodeUnknownEffect(Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.String, result: McpSchema.CallToolResult }));

// --- [FIXTURES] ------------------------------------------------------------------------

const INITIALIZE = { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: McpProtocol.v2025_11_25.protocolVersion, capabilities: {}, clientInfo: { name: 'gate', version: '1.0.0' } } } as const;
const registering = <E>(add: (server: McpServer.McpServer['Service']) => Effect.Effect<void, E>) => Layer.effectDiscard(McpServer.McpServer.use(add));
const Registrations = [
    { registered: 'tool', changed: 'tools', registrations: (annotations: Context.Context<never>) => Layer.effectDiscard(ToolCall.register(Toggled, { annotations })).pipe(Layer.provide(Toggled.toLayer({ toggled: () => Effect.succeed('ok') }))) },
    {
        registered: 'resource',
        changed: 'resources',
        registrations: (annotations: Context.Context<never>) => registering((server) => server.addResource({ resource: McpSchema.Resource.make({ uri: 'test://toggled', name: 'toggled' }), annotations, handle: Effect.succeed(McpSchema.ReadResourceResult.make({ contents: [] })) })),
    },
    {
        registered: 'resource template',
        changed: 'resources',
        registrations: (annotations: Context.Context<never>) =>
            registering((server) => server.addResourceTemplate({ template: McpSchema.ResourceTemplate.make({ uriTemplate: 'test://toggled/{id}', name: 'toggled' }), annotations, routerPath: 'test:://toggled/:0', completions: {}, handle: () => Effect.succeed(McpSchema.ReadResourceResult.make({ contents: [] })) })),
    },
    { registered: 'prompt', changed: 'prompts', registrations: (annotations: Context.Context<never>) => registering((server) => server.addPrompt({ prompt: McpSchema.Prompt.make({ name: 'toggled' }), annotations, completions: {}, handle: () => Effect.succeed(McpSchema.GetPromptResult.make({ messages: [] })) })) },
] as const;

const jobs = Effect.fnUntraced(function* () {
    const [ended, started, done, waiting, finalized] = yield* Effect.all([Queue.unbounded<string>(), Deferred.make<void>(), Deferred.make<string>(), Deferred.make<void>(), Deferred.make<void>()]);
    const registrations = Layer.effectDiscard(ToolCall.register(Jobs)).pipe(
        Layer.provide(
            Jobs.toLayer({
                work: Effect.fnUntraced(function* () {
                    const call = yield* ToolCall;
                    yield* call.returnEarly(Stream.fromQueue(ended));
                    yield* Deferred.succeed(started, undefined);
                    return yield* Deferred.await(done).pipe(Effect.ensuring(Deferred.succeed(finalized, undefined)));
                }),
                await_work: () => Deferred.succeed(waiting, undefined).pipe(Effect.andThen(ToolCall.use(({ awaitRunning }) => awaitRunning)), Effect.as('ready')),
            }),
        ),
    );
    return { registrations, ended, started, done, waiting, finalized };
});

const begin = Effect.fnUntraced(function* (client: Effect.Success<ReturnType<typeof SampleServer.connect>>['client']) {
    const result = yield* client.callTool({ name: 'test_value', arguments: { value: 'started' } });
    const [line, value] = SampleServer.lines(result);
    assert.deepStrictEqual([result.isError, value], [false, 'started']);
    return yield* Effect.fromOption(SampleServer.issued(line));
});

const noticeSession = Effect.fnUntraced(function* (limit: number) {
    const [events, entered, finish, processed] = yield* Effect.all([Queue.unbounded<Notice>(), Deferred.make<void>(), Deferred.make<void>(), Queue.unbounded<string>()]);
    const tools = Layer.effectDiscard(ToolCall.register(NoticeTools)).pipe(
        Layer.provide(
            NoticeTools.toLayer({
                select: ({ value }) => ServerHandle.use(({ set }) => set(Selection, value)).pipe(Effect.as(value)),
                read_selection: () => ServerHandle.use(({ get }) => get(Selection)),
                read_counter: () => ServerHandle.use(({ get }) => get(Counter)),
                hold_selection: ({ next }) => Deferred.succeed(entered, undefined).pipe(Effect.andThen(Deferred.await(finish)), Effect.andThen(ServerHandle.use(({ get, set }) => (next === undefined ? get(Selection) : set(Selection, next).pipe(Effect.as(next)))))),
            }),
        ),
    );
    const { client, server } = yield* SampleServer.connect(tools, { limit });
    yield* server.events({
        stream: Stream.fromQueue(events).pipe(Stream.flatMap((event) => Stream.concat(Stream.succeed(event), Stream.fromEffectDrain(Queue.offer(processed, event.value))))),
        route: ({ value, key, target, increment }, state) =>
            target === undefined || Context.get(state, Selection) === target ? Option.some({ notice: { event: value, ...(key !== undefined && { key }) }, ...(increment === true && { state: Context.add(state, Counter, Context.get(state, Counter) + 1) }) }) : Option.none(),
    });
    return {
        client,
        entered,
        finish,
        emit: (event: Notice) =>
            Queue.offer(events, event).pipe(
                Effect.andThen(Queue.take(processed)),
                Effect.tap((value) => Effect.sync(() => assert.strictEqual(value, event.value))),
            ),
        select: Effect.fnUntraced(function* (value: string) {
            const result = yield* client.callTool({ name: 'select', arguments: { value } });
            const [line, selected] = SampleServer.lines(result);
            assert.deepStrictEqual([result.isError, selected], [false, value]);
            return yield* Effect.fromOption(SampleServer.issued(line));
        }),
        read: (handle: string) => client.callTool({ name: 'read_selection', arguments: { handle } }),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('detached calls', () => {
    it.effect('returns early at the configured answer deadline even without an end signal', () =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const job = yield* jobs();
                const { client } = yield* SampleServer.connect(job.registrations, { within: Duration.seconds(2) });
                const handle = yield* begin(client);
                const running = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle } }));
                yield* Deferred.await(job.started);
                yield* settle;
                yield* TestClock.adjust('1999 millis');
                yield* settle;
                assert.isUndefined(running.pollUnsafe());
                yield* TestClock.adjust('1 millis');
                yield* settle;
                const detached = running.pollUnsafe();
                assert.isDefined(detached, 'the configured deadline passed while the handler remained blocked');
                const early = yield* yield* Effect.fromNullishOr(detached);
                const notices = yield* Schema.decodeEffect(Schema.Json.pipe(Schema.fromJsonString, Schema.Array))(SampleServer.lines(early));
                assert.deepStrictEqual([early.isError === true, notices], [false, [{ early: { call: 2, tool: 'work' } }]]);
                yield* Deferred.succeed(job.done, 'done');
            }),
        ),
    );

    it.effect('returns early with the end signal, lists the outstanding call and later delivers its completed result once', () =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const job = yield* jobs();
                const { client } = yield* SampleServer.connect(job.registrations);
                const handle = yield* begin(client);
                const call = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle } }));
                yield* Deferred.await(job.started);
                yield* Queue.offer(job.ended, 'window changed');
                const early = yield* Fiber.join(call);
                assert.deepStrictEqual([early.isError === true, yield* Schema.decodeUnknownEffect(Early)(SampleServer.lines(early)[0])], [false, { early: { call: 2, tool: 'work', ended: 'window changed' } }]);
                const pending = yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'checking' } });
                assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Pending)(SampleServer.lines(pending)[0]), SampleServer.lines(pending)[1]], [{ pending: [{ call: 2, tool: 'work' }] }, 'checking']);
                const waiter = yield* Effect.forkChild(client.callTool({ name: 'await_work', arguments: { handle } }));
                yield* Deferred.await(job.waiting);
                yield* settle;
                assert.isUndefined(waiter.pollUnsafe());
                yield* Deferred.succeed(job.done, 'calculated answer');
                const waited = yield* Fiber.join(waiter);
                assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(SampleServer.lines(waited)[0]), SampleServer.lines(waited)[1]], [{ notices: [{ finished: { call: 2, tool: 'work', text: ['calculated answer'] } }] }, 'ready']);
                assert.deepStrictEqual(SampleServer.lines(yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'later' } })), ['later']);
            }),
        ),
    );

    it.effect(
        'drains a detached handler and reports its interruption to a later call',
        Effect.fnUntraced(function* () {
            const job = yield* jobs();
            const { client, server } = yield* SampleServer.connect(job.registrations);
            const handle = yield* begin(client);
            const call = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle } }));
            yield* Deferred.await(job.started);
            yield* Queue.offer(job.ended, 'later');
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(SampleServer.lines(yield* Fiber.join(call))[0]), { early: { call: 2, tool: 'work', ended: 'later' } });
            yield* server.drain;
            assert.isTrue(yield* Deferred.isDone(job.finalized));
            const [leading, value] = SampleServer.lines(yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'after drain' } }));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(leading), value], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, 'after drain']);
        }),
    );
});

describe('notices delivered through handle results', () => {
    it.effect(
        'isolates selected state and routes a notice only to the selected target, consuming it once',
        Effect.fnUntraced(function* () {
            const { select, emit, read } = yield* noticeSession(8);
            const alpha = yield* select('alpha');
            const beta = yield* select('beta');
            assert.notStrictEqual(alpha, beta);
            yield* emit({ value: 'alpha updated', target: 'alpha' });
            const targeted = yield* read(alpha);
            const other = yield* read(beta);
            const consumed = yield* read(alpha);
            const [leading, selection] = SampleServer.lines(targeted);
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Leading)(leading), { notices: ['alpha updated'] });
            assert.deepStrictEqual([targeted.isError, selection, SampleServer.lines(other), SampleServer.lines(consumed)], [false, 'alpha', ['beta'], ['alpha']]);
        }),
    );

    it.effect(
        'keeps the newest notice for a key and reports dropped oldest entries once when the ring is full',
        Effect.fnUntraced(function* () {
            const { select, emit, read } = yield* noticeSession(2);
            const handle = yield* select('alpha');
            yield* emit({ value: 'obsolete progress', key: 'progress' });
            yield* emit({ value: 'sample ready' });
            yield* emit({ value: 'latest progress', key: 'progress' });
            yield* emit({ value: 'completed' });
            const [leading, selection] = SampleServer.lines(yield* read(handle));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ dropped: 1, notices: ['latest progress', 'completed'] }, 'alpha']);
            assert.deepStrictEqual(SampleServer.lines(yield* read(handle)), ['alpha']);
        }),
    );

    it.effect(
        'drains queued notices to the first shared-handle call that answers and delivers them once',
        Effect.fnUntraced(function* () {
            const { client, select, emit, read, entered, finish } = yield* noticeSession(8);
            const handle = yield* select('alpha');
            const running = yield* Effect.forkChild(client.callTool({ name: 'hold_selection', arguments: { handle } }));
            yield* Deferred.await(entered);
            yield* emit({ value: 'held notice' });
            const [leading, selection] = SampleServer.lines(yield* read(handle));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ notices: ['held notice'] }, 'alpha']);
            yield* Deferred.succeed(finish, undefined);
            assert.deepStrictEqual(SampleServer.lines(yield* Fiber.join(running)), ['alpha']);
            assert.deepStrictEqual(SampleServer.lines(yield* read(handle)), ['alpha']);
        }),
    );

    it.effect(
        'defers event state routing during an in-progress call so queued state updates compose without clobbering handle updates',
        Effect.fnUntraced(function* () {
            const { client, select, emit, read, entered, finish } = yield* noticeSession(8);
            const handle = yield* select('alpha');
            const running = yield* Effect.forkChild(client.callTool({ name: 'hold_selection', arguments: { handle, next: 'beta' } }));
            yield* Deferred.await(entered);
            yield* emit({ value: 'first state update', increment: true });
            yield* emit({ value: 'post-update target', target: 'beta', increment: true });
            yield* Deferred.succeed(finish, undefined);
            const [leading, selection] = SampleServer.lines(yield* Fiber.join(running));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ notices: ['first state update', 'post-update target'] }, 'beta']);
            assert.deepStrictEqual(SampleServer.lines(yield* read(handle)), ['beta']);
            assert.deepStrictEqual(SampleServer.lines(yield* client.callTool({ name: 'read_counter', arguments: { handle } })), ['2']);
        }),
    );
});

describe('DNS-rebinding gate of an endpoint bound to 192.0.2.10:7000 allowing mcp.example', () => {
    it.live.each([
        ['host', '127.0.0.1:9'],
        ['host', '[::1]:7000'],
        ['host', 'mcp.example:8080'],
        ['host', '192.0.2.10:7000'],
        ['origin', 'http://localhost:7000'],
        ['origin', 'https://mcp.example'],
        ['origin', 'http://192.0.2.10:7000'],
    ] as const)(
        'initializes with allowed request headers %j',
        Effect.fnUntraced(function* ([header, value]) {
            const { post, messages } = yield* SampleServer.open(McpProtocol.v2025_11_25, { handshake: false });
            const frames = yield* post(INITIALIZE, { headers: { [header]: value } }).pipe(Effect.flatMap(messages));
            const decoded = yield* Schema.decodeUnknownEffect(Schema.Tuple([Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Literal(1), result: McpSchema.InitializeResult })]))(frames);
            assert.strictEqual(decoded[0].result.protocolVersion, '2025-11-25');
        }),
    );

    it.live(
        'refuses a request addressed to disallowed Host with 403 Problem JSON',
        Effect.fnUntraced(function* () {
            const { post } = yield* SampleServer.open(McpProtocol.v2025_11_25, { handshake: false });
            const response = yield* post(INITIALIZE, { headers: { host: 'attacker.example:7000' } });
            assert.strictEqual(response.status, 403);
            assert.include(response.headers.get('content-type') ?? '', 'application/problem+json');
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Problem)(yield* Effect.promise(() => response.json())), { type: 'about:blank', status: 403, title: 'Forbidden' });
        }),
    );

    it.live(
        'refuses a request from disallowed Origin with 403 JSON-RPC error',
        Effect.fnUntraced(function* () {
            const origin = 'http://localhost:7001';
            const { post } = yield* SampleServer.open(McpProtocol.v2025_11_25, { handshake: false });
            const response = yield* post(INITIALIZE, { headers: { origin } });
            assert.strictEqual(response.status, 403);
            assert.include(response.headers.get('content-type') ?? '', 'application/json');
            const denied = yield* Schema.decodeUnknownEffect(OriginRefused)(yield* Effect.promise(() => response.json()));
            assert.strictEqual(denied.error.message, `Origin '${origin}' is not allowed`);
        }),
    );
});

describe('session of a stateful client', () => {
    it.live(
        'states the instructions of the server and of each visible registration at initialize, never those of a hidden one',
        Effect.fnUntraced(function* () {
            const { initialize, messages } = yield* SampleServer.open(McpProtocol.v2025_11_25, { handshake: false });
            const [message] = yield* Effect.flatMap(initialize, messages);
            const lines = (yield* Schema.decodeUnknownEffect(Instructed)(message)).result.instructions.split('\n');
            assert.deepStrictEqual(lines, [SampleServer.INSTRUCTIONS.stated, SampleServer.INSTRUCTIONS.shown]);
        }),
    );

    it.live(
        'reports each progress step under the token of its request before the result, and none to a request without a token',
        Effect.fnUntraced(function* () {
            const { call } = yield* SampleServer.open(McpProtocol.v2025_11_25);
            const tokened = yield* call('tools/call', { name: 'test_tool_with_progress', arguments: {}, _meta: { progressToken: 'progress-1' } }, 'tokened');
            const plain = yield* call('tools/call', { name: 'test_tool_with_progress', arguments: {} }, 'plain');
            const answered = yield* Effect.forEach([tokened.at(-1), ...plain], (message) => readAnswer(message));
            assert.deepStrictEqual(
                [yield* Effect.forEach(tokened.slice(0, -1), (message) => Schema.decodeUnknownEffect(Progress)(message)), answered.map(({ id, result }) => [id, result.isError, SampleServer.lines(result).at(-1)])],
                [
                    [0, 50, 100].map((progress) => ({ method: 'notifications/progress', params: { progressToken: 'progress-1', progress, total: 100 } })),
                    [
                        ['tokened', false, 'done'],
                        ['plain', false, 'done'],
                    ],
                ],
            );
        }),
    );
});

describe('keep-alive progress', () => {
    it.effect(
        'advances idle progress after one minute and offsets the next report under a numeric token',
        Effect.fnUntraced(function* () {
            const [started, resume] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const registrations = Layer.effectDiscard(ToolCall.register(ProgressTool)).pipe(
                Layer.provide(
                    ProgressTool.toLayer({ calculation: () => ToolCall.use(({ progress }) => progress({ progress: 3, total: 10 }).pipe(Effect.andThen(Deferred.succeed(started, undefined)), Effect.andThen(Deferred.await(resume)), Effect.andThen(progress({ progress: 5, total: 10 })), Effect.as('complete'))) }),
                ),
            );
            const { client } = yield* SampleServer.connect(registrations, { within: Duration.minutes(5) });
            const pending = yield* Effect.forkChild(client.callTool({ name: 'calculation', arguments: {}, _meta: { progressToken: 81 } }));
            yield* Deferred.await(started);
            const first = yield* Queue.take(client.notifications);
            assert.deepStrictEqual(first, { _tag: 'Notification', method: 'notifications/progress', payload: { progressToken: 81, progress: 3, total: 10 } });
            yield* TestClock.adjust('59 seconds');
            assert.strictEqual(yield* Queue.size(client.notifications), 0);
            yield* TestClock.adjust('1 second');
            const tick = yield* Queue.take(client.notifications);
            assert.deepStrictEqual(tick, { _tag: 'Notification', method: 'notifications/progress', payload: { progressToken: 81, progress: 4 } });
            yield* Deferred.succeed(resume, undefined);
            const final = yield* Queue.take(client.notifications);
            assert.deepStrictEqual(final, { _tag: 'Notification', method: 'notifications/progress', payload: { progressToken: 81, progress: 6, total: 11 } });
            assert.deepStrictEqual(SampleServer.lines(yield* Fiber.join(pending)).slice(1), ['complete']);
        }),
    );
});

describe('visibility of registrations', () => {
    it.effect.each(Registrations)('announces $changed at each change of visibility of a registered $registered, the first included, and stays silent while it holds', ({ changed, registrations }) =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const shown = yield* Ref.make(true);
                const { client, server } = yield* SampleServer.connect(registrations(Context.make(Server.Visibility, Ref.get(shown))));
                const heard = Effect.andThen(settle, Queue.clear(client.notifications)).pipe(Effect.map((notifications) => Array.map(notifications, Struct.get('method'))));
                yield* heard;
                const announced = yield* Effect.forEach([false, false, true, true], (visible) => Ref.set(shown, visible).pipe(Effect.andThen(server.notifyListChanged), Effect.andThen(heard)));
                const announcement = `notifications/${changed}/list_changed`;
                assert.deepStrictEqual(announced, [[announcement], [], [announcement], []]);
            }),
        ),
    );
});

describe('server name', () => {
    it.effect.each(['a', 'mcp+v1.2-beta'] as const)('accepts RFC 3986 scheme %s', (candidate) =>
        Effect.map(Server.scheme(candidate), (decoded) => {
            assert.strictEqual<string>(decoded, candidate);
        }),
    );

    it.effect.each(['', '1abc', 'bad_name', 'has space', 'a:b'] as const)('refuses %j, no RFC 3986 scheme', (candidate) =>
        Server.scheme(candidate).pipe(
            Effect.flip,
            Effect.map(({ message }) => assert.include(message, 'Expected a string matching the RegExp')),
        ),
    );
});

describe('endpoint whose application fails to start', () => {
    it.live(
        'answers a request with an internal error naming the failure, a notification with 202, and GET and DELETE with 503',
        Effect.fnUntraced(function* () {
            const [name, address] = yield* Effect.all([Server.scheme('sample'), Effect.fromResult(Host.hostPortFromString('192.0.2.10:7000'))]);
            const { handler, dispose } = HttpRouter.toWebHandler(
                Server.routes({ name, version: '1.0.0' }, { retention: Duration.minutes(1), limit: 64, within: Duration.minutes(1), address, hosts: [], instructions: [] }, new Cause.IllegalArgumentError('sample failed to open').pipe(Layer.effectDiscard)).pipe(
                    Layer.provide(McpServer.McpServer.layer),
                    Layer.provide([layerAead, layerSecureRandom, HttpServer.layerServices]),
                ),
                { disableLogger: true },
            );
            yield* Effect.addFinalizer(() => Effect.promise(dispose));
            const answered = yield* Effect.promise(() => handler(new Request('http://localhost/', { method: 'POST', headers: { 'content-type': 'application/json' }, body: '{"jsonrpc":"2.0","id":47,"method":"ping"}' })));
            const error = yield* Schema.decodeUnknownEffect(Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Literal(47), error: Schema.Struct({ code: Schema.Int, message: Schema.String }) }))(yield* Effect.promise(() => answered.json()));
            assert.strictEqual(error.error.code, -32_603);
            assert.include(error.error.message, 'sample failed to open');
            assert.strictEqual((yield* Effect.promise(() => handler(new Request('http://localhost/', { method: 'POST', headers: { 'content-type': 'application/json' }, body: '{"jsonrpc":"2.0","method":"notifications/initialized"}' })))).status, 202);
            assert.strictEqual((yield* Effect.promise(() => handler(new Request('http://localhost/')))).status, 503);
            assert.strictEqual((yield* Effect.promise(() => handler(new Request('http://localhost/', { method: 'DELETE' })))).status, 503);
        }),
    );
});

describe('reserved fields', () => {
    it.live(
        'excludes tools declaring server-owned fields while admitting an ordinary tool',
        Effect.fnUntraced(function* () {
            const { client } = yield* SampleServer.connect(Layer.effectDiscard(ToolCall.register(Reserved)).pipe(Layer.provide(Reserved.toLayer({ input_reserved: () => Effect.succeed('not admitted'), output_reserved: () => Effect.succeed({ notices: [] }), admitted: ({ value }) => Effect.succeed(value) }))));
            const tools = yield* SampleServer.names(client);
            assert.deepStrictEqual([tools.includes('input_reserved'), tools.includes('output_reserved'), tools.includes('admitted')], [false, false, true]);
            const normal = yield* client.callTool({ name: 'admitted', arguments: { value: 'normal' } });
            assert.deepStrictEqual([normal.isError, SampleServer.lines(normal)[1]], [false, 'normal']);
        }),
    );
});
