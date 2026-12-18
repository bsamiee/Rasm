import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Duration, Effect, Fiber, FiberDiagnostics, Layer, Option, Queue, Schema, Stream, Struct } from 'effect';
import { McpProtocol, McpServer, Tool, Toolkit } from 'effect/ai';
import { HttpRouter, HttpServer } from 'effect/http';
import { Host } from 'effect/net';
import { TestClock } from 'effect/testing';
import { Fixtures } from '#/conformance-server';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INITIALIZE = { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: McpProtocol.v2025_11_25.protocolVersion, capabilities: {}, clientInfo: { name: 'gate', version: '1.0.0' } } } as const;

// --- [MODELS] --------------------------------------------------------------------------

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
    Tool.make('select', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String, dependencies: [Server.Handle] }),
    Tool.make('read_selection', { success: Schema.String, dependencies: [Server.Handle] }),
    Tool.make('read_counter', { success: Schema.Int, dependencies: [Server.Handle] }),
    Tool.make('hold_selection', { parameters: Schema.Struct({ next: Schema.optionalKey(Schema.String) }), success: Schema.String, dependencies: [Server.Handle] }),
);
const Instructed = Schema.Struct({ result: Schema.Struct({ instructions: Schema.String }) });
const Problem = Schema.Struct({ type: Schema.Literal('about:blank'), status: Schema.Literal(403), title: Schema.Literal('Forbidden') });
const OriginRefused = Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Null, error: Schema.Struct({ code: Schema.Literal(-32_600), message: Schema.String }) });
const ProgressTool = Toolkit.make(Tool.make('calculation', { success: Schema.String }));
const Answered = Schema.Struct({ id: Schema.String, result: Schema.Struct({ content: Schema.NonEmptyArray(Schema.Unknown) }) });
const Progress = Schema.Struct({ method: Schema.Literal('notifications/progress'), params: Schema.Struct({ progressToken: Schema.Union([Schema.String, Schema.Finite]), progress: Schema.Finite, total: Schema.optionalKey(Schema.Finite) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const begin = Effect.fnUntraced(function* (client: Effect.Success<ReturnType<typeof Fixtures.connected>>['client']) {
    const result = yield* client.callTool({ name: 'test_value', arguments: { value: 'started' } });
    const [line, value] = Fixtures.lines(result);
    assert.deepStrictEqual([result.isError, value], [false, 'started']);
    return yield* Effect.fromOption(Fixtures.issued(line));
});

const noticeFixture = Effect.fnUntraced(function* (limit: number) {
    const [events, entered, finish, processed] = yield* Effect.all([Queue.unbounded<Notice>(), Deferred.make<void>(), Deferred.make<void>(), Queue.unbounded<string>()]);
    const tools = Layer.effectDiscard(ToolCall.register(NoticeTools)).pipe(
        Layer.provide(
            NoticeTools.toLayer({
                select: ({ value }) => Server.Handle.use(({ set }) => set(Selection, value)).pipe(Effect.as(value)),
                read_selection: () => Server.Handle.use(({ get }) => get(Selection)),
                read_counter: () => Server.Handle.use(({ get }) => get(Counter)),
                hold_selection: ({ next }) => Deferred.succeed(entered, undefined).pipe(Effect.andThen(Deferred.await(finish)), Effect.andThen(Server.Handle.use(({ get, set }) => (next === undefined ? get(Selection) : set(Selection, next).pipe(Effect.as(next)))))),
            }),
        ),
    );
    const { client, server } = yield* Fixtures.connected(tools, { limit });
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
            const [line, selected] = Fixtures.lines(result);
            assert.deepStrictEqual([result.isError, selected], [false, value]);
            return yield* Effect.fromOption(Fixtures.issued(line));
        }),
        read: (handle: string) => client.callTool({ name: 'read_selection', arguments: { handle } }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('detached calls', () => {
    it.effect(
        'returns early at the configured answer deadline even without an end signal',
        Effect.fnUntraced(function* () {
            const diagnostics = yield* FiberDiagnostics.make();
            yield* Effect.gen(function* () {
                const job = yield* jobs();
                const { client } = yield* Fixtures.connected(job.registrations, { within: Duration.seconds(2) });
                const handle = yield* begin(client);
                const running = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle } }));
                yield* Deferred.await(job.started);
                yield* FiberDiagnostics.settle(diagnostics);
                yield* TestClock.adjust('1999 millis');
                yield* FiberDiagnostics.settle(diagnostics);
                assert.isUndefined(running.pollUnsafe());
                yield* TestClock.adjust('1 millis');
                yield* FiberDiagnostics.settle(diagnostics);
                const detached = running.pollUnsafe();
                assert.isDefined(detached, 'the configured deadline passed while the handler remained blocked');
                const early = yield* yield* Effect.fromNullishOr(detached);
                const notices = yield* Schema.decodeEffect(Schema.Json.pipe(Schema.fromJsonString, Schema.Array))(Fixtures.lines(early));
                assert.deepStrictEqual([early.isError === true, notices], [false, [{ early: { call: 2, tool: 'work' }, handle }]]);
                yield* Deferred.succeed(job.done, 'done');
            }).pipe(Effect.scoped, Effect.withSupervisor(diagnostics));
            assert.deepStrictEqual(yield* FiberDiagnostics.snapshot(diagnostics), []);
        }),
    );

    it.effect(
        'returns early with the end signal, lists the outstanding call and later delivers its completed result once',
        Effect.fnUntraced(function* () {
            const job = yield* jobs();
            const { client } = yield* Fixtures.connected(job.registrations);
            const handle = yield* begin(client);
            const call = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle } }));
            yield* Deferred.await(job.started);
            yield* Queue.offer(job.ended, 'window changed');
            const early = yield* Fiber.join(call);
            assert.deepStrictEqual([early.isError === true, yield* Schema.decodeUnknownEffect(Early)(Fixtures.lines(early)[0])], [false, { early: { call: 2, tool: 'work', ended: 'window changed' } }]);
            const pending = yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'checking' } });
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Pending)(Fixtures.lines(pending)[0]), Fixtures.lines(pending)[1]], [{ pending: [{ call: 2, tool: 'work' }] }, 'checking']);
            const waiter = yield* Effect.forkChild(client.callTool({ name: 'await_work', arguments: { handle } }));
            yield* Deferred.await(job.waiting);
            yield* TestClock.adjust('1 second');
            assert.isUndefined(waiter.pollUnsafe());
            yield* Deferred.succeed(job.done, 'calculated answer');
            const waited = yield* Fiber.join(waiter);
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(Fixtures.lines(waited)[0]), Fixtures.lines(waited)[1]], [{ notices: [{ finished: { call: 2, tool: 'work', text: ['calculated answer'] } }] }, 'ready']);
            assert.deepStrictEqual(Fixtures.lines(yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'later' } })), ['later']);
        }),
    );

    it.effect(
        'drains a detached handler and reports its interruption to a later call',
        Effect.fnUntraced(function* () {
            const job = yield* jobs();
            const { client, server } = yield* Fixtures.connected(job.registrations);
            const handle = yield* begin(client);
            const call = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle } }));
            yield* Deferred.await(job.started);
            yield* Queue.offer(job.ended, 'later');
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(Fixtures.lines(yield* Fiber.join(call))[0]), { early: { call: 2, tool: 'work', ended: 'later' } });
            yield* server.drain;
            assert.isTrue(yield* Deferred.isDone(job.finalized));
            const [leading, value] = Fixtures.lines(yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'after drain' } }));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(leading), value], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, 'after drain']);
        }),
    );
});

describe('notices delivered through handle results', () => {
    it.effect(
        'isolates selected state and routes a notice only to the selected target, consuming it once',
        Effect.fnUntraced(function* () {
            const { select, emit, read } = yield* noticeFixture(8);
            const alpha = yield* select('alpha');
            const beta = yield* select('beta');
            assert.notStrictEqual(alpha, beta);
            yield* emit({ value: 'alpha updated', target: 'alpha' });
            const targeted = yield* read(alpha);
            const other = yield* read(beta);
            const consumed = yield* read(alpha);
            const [leading, selection] = Fixtures.lines(targeted);
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Leading)(leading), { notices: ['alpha updated'] });
            assert.deepStrictEqual([targeted.isError, selection, Fixtures.lines(other), Fixtures.lines(consumed)], [false, 'alpha', ['beta'], ['alpha']]);
        }),
    );

    it.effect(
        'keeps the newest notice for a key and reports dropped oldest entries once when the ring is full',
        Effect.fnUntraced(function* () {
            const { select, emit, read } = yield* noticeFixture(2);
            const handle = yield* select('alpha');
            yield* emit({ value: 'obsolete progress', key: 'progress' });
            yield* emit({ value: 'sample ready' });
            yield* emit({ value: 'latest progress', key: 'progress' });
            yield* emit({ value: 'completed' });
            const [leading, selection] = Fixtures.lines(yield* read(handle));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ dropped: 1, notices: ['latest progress', 'completed'] }, 'alpha']);
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['alpha']);
        }),
    );

    it.effect(
        'holds notices while two calls use the handle and delivers them after the other call completes',
        Effect.fnUntraced(function* () {
            const { client, select, emit, read, entered, finish } = yield* noticeFixture(8);
            const handle = yield* select('alpha');
            const running = yield* Effect.forkChild(client.callTool({ name: 'hold_selection', arguments: { handle } }));
            yield* Deferred.await(entered);
            yield* emit({ value: 'held notice' });
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['alpha']);
            yield* Deferred.succeed(finish, undefined);
            const [leading, selection] = Fixtures.lines(yield* Fiber.join(running));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ notices: ['held notice'] }, 'alpha']);
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['alpha']);
        }),
    );

    it.effect(
        'defers event state routing during an in-progress call so queued state updates compose without clobbering handle updates',
        Effect.fnUntraced(function* () {
            const { client, select, emit, read, entered, finish } = yield* noticeFixture(8);
            const handle = yield* select('alpha');
            const running = yield* Effect.forkChild(client.callTool({ name: 'hold_selection', arguments: { handle, next: 'beta' } }));
            yield* Deferred.await(entered);
            yield* emit({ value: 'first state update', increment: true });
            yield* emit({ value: 'post-update target', target: 'beta', increment: true });
            yield* Deferred.succeed(finish, undefined);
            const [leading, selection] = Fixtures.lines(yield* Fiber.join(running));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ notices: ['first state update', 'post-update target'] }, 'beta']);
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['beta']);
            assert.deepStrictEqual(Fixtures.lines(yield* client.callTool({ name: 'read_counter', arguments: { handle } })), ['2']);
        }),
    );
});

describe('DNS-rebinding gate of an endpoint bound to 192.0.2.10:7000 allowing mcp.example', () => {
    it.live.each([
        { host: 'attacker.example:7000', status: 403 },
        { host: '127.0.0.1:9', status: 200 },
        { host: '[::1]:7000', status: 200 },
        { host: 'mcp.example:8080', status: 200 },
        { host: '192.0.2.10:7000', status: 200 },
    ] as const)(
        'answers a request addressed to Host $host with $status',
        Effect.fnUntraced(function* ({ host, status }) {
            const { post, messages } = yield* Fixtures.opened(McpProtocol.v2025_11_25, { handshake: false });
            const response = yield* post(INITIALIZE, { headers: { host } });
            assert.strictEqual(response.status, status);
            yield* status === 403
                ? Effect.gen(function* () {
                      assert.include(response.headers.get('content-type') ?? '', 'application/problem+json');
                      assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Problem)(yield* Effect.promise(() => response.json())), { type: 'about:blank', status: 403, title: 'Forbidden' });
                  })
                : Effect.flatMap(messages(response), ([message]) => Schema.decodeUnknownEffect(Instructed)(message));
        }),
    );

    it.live.each([
        { origin: 'http://localhost:7001', status: 403 },
        { origin: 'http://localhost:7000', status: 200 },
        { origin: 'https://mcp.example', status: 200 },
        { origin: 'http://192.0.2.10:7000', status: 200 },
    ] as const)(
        'answers a request from Origin $origin with $status',
        Effect.fnUntraced(function* ({ origin, status }) {
            const { post, messages } = yield* Fixtures.opened(McpProtocol.v2025_11_25, { handshake: false });
            const response = yield* post(INITIALIZE, { headers: { origin } });
            assert.strictEqual(response.status, status);
            yield* status === 403
                ? Effect.gen(function* () {
                      assert.include(response.headers.get('content-type') ?? '', 'application/json');
                      const denied = yield* Schema.decodeUnknownEffect(OriginRefused)(yield* Effect.promise(() => response.json()));
                      assert.strictEqual(denied.error.message, `Origin '${origin}' is not allowed`);
                  })
                : Effect.flatMap(messages(response), ([message]) => Schema.decodeUnknownEffect(Instructed)(message));
        }),
    );
});

describe('session of a stateful client', () => {
    it.live(
        'states the instructions of the server and of each visible registration at initialize, never those of a hidden one',
        Effect.fnUntraced(function* () {
            const { initialize, messages } = yield* Fixtures.opened(McpProtocol.v2025_11_25, { handshake: false });
            const [message] = yield* Effect.flatMap(initialize, messages);
            const lines = (yield* Schema.decodeUnknownEffect(Instructed)(message)).result.instructions.split('\n');
            assert.deepStrictEqual(lines, [Fixtures.INSTRUCTIONS.stated, Fixtures.INSTRUCTIONS.shown]);
        }),
    );

    it.live(
        'reports each progress step under the token of its request before the result, and none to a request without a token',
        Effect.fnUntraced(function* () {
            const { call } = yield* Fixtures.opened(McpProtocol.v2025_11_25);
            const tokened = yield* call('tools/call', { name: 'test_tool_with_progress', arguments: {}, _meta: { progressToken: 'progress-1' } }, 'tokened');
            const plain = yield* call('tools/call', { name: 'test_tool_with_progress', arguments: {} }, 'plain');
            assert.deepStrictEqual(
                { before: Array.map(tokened.slice(0, -1), (message) => Schema.decodeUnknownOption(Progress)(message)), answered: Array.map([tokened.at(-1), ...plain], (message) => Option.map(Schema.decodeUnknownOption(Answered)(message), Struct.get('id'))) },
                { before: [0, 50, 100].map((progress) => Option.some({ method: 'notifications/progress', params: { progressToken: 'progress-1', progress, total: 100 } })), answered: [Option.some('tokened'), Option.some('plain')] },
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
            const { client } = yield* Fixtures.connected(registrations, { within: Duration.minutes(5) });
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
            assert.deepStrictEqual(Fixtures.lines(yield* Fiber.join(pending)).slice(1), ['complete']);
        }),
    );
});

describe('server declarations and configuration', () => {
    it.live(
        'answers a JSON-RPC request with an internal error naming the startup failure and a GET with 503 when the application fails to start',
        Effect.fnUntraced(function* () {
            const [name, address] = yield* Effect.all([Server.scheme('fixture'), Effect.fromResult(Host.hostPortFromString('192.0.2.10:7000'))]);
            const { handler, dispose } = HttpRouter.toWebHandler(
                Server.routes({ name, version: '1.0.0' }, { retention: Duration.minutes(1), limit: 64, within: Duration.minutes(1), address, hosts: [], instructions: [] }, new Cause.IllegalArgumentError('fixture failed to open').pipe(Layer.effectDiscard)).pipe(
                    Layer.provide(McpServer.McpServer.layer),
                    Layer.provide([layerAead, layerSecureRandom, HttpServer.layerServices]),
                ),
                { disableLogger: true },
            );
            yield* Effect.addFinalizer(() => Effect.promise(dispose));
            const answered = yield* Effect.promise(() => handler(new Request('http://localhost/', { method: 'POST', headers: { 'content-type': 'application/json' }, body: '{"jsonrpc":"2.0","id":47,"method":"ping"}' })));
            const error = yield* Schema.decodeUnknownEffect(Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Literal(47), error: Schema.Struct({ code: Schema.Int, message: Schema.String }) }))(yield* Effect.promise(() => answered.json()));
            assert.strictEqual(error.error.code, -32_603);
            assert.include(error.error.message, 'fixture failed to open');
            assert.strictEqual((yield* Effect.promise(() => handler(new Request('http://localhost/')))).status, 503);
        }),
    );

    it.live(
        'excludes tools declaring server-owned fields while admitting an ordinary tool',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.connected(Layer.effectDiscard(ToolCall.register(Reserved)).pipe(Layer.provide(Reserved.toLayer({ input_reserved: () => Effect.succeed('not admitted'), output_reserved: () => Effect.succeed({ notices: [] }), admitted: ({ value }) => Effect.succeed(value) }))));
            const tools = yield* Fixtures.names(client);
            assert.deepStrictEqual([tools.includes('input_reserved'), tools.includes('output_reserved'), tools.includes('admitted')], [false, false, true]);
            const normal = yield* client.callTool({ name: 'admitted', arguments: { value: 'normal' } });
            assert.deepStrictEqual([normal.isError, Fixtures.lines(normal)[1]], [false, 'normal']);
        }),
    );
});
