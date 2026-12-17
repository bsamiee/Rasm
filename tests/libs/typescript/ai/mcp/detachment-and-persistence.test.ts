import { createServer } from 'node:http';
import { backup, DatabaseSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';
import { layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layerServer } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { Cli } from '@rasm/mcp/cli.node';
import { ServerConfig } from '@rasm/mcp/client/server-config.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, ConfigProvider, Context, Deferred, Duration, Effect, Fiber, FiberDiagnostics, FileSystem, Layer, Option, Path, Queue, Schedule, Schema, Stdio, Stream } from 'effect';
import { McpClient, McpProtocol, McpSchema, Tool, Toolkit } from 'effect/ai';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpServer } from 'effect/http';
import { Host } from 'effect/net';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';
import { Fixtures } from '#/fixtures';

// --- [MODELS] --------------------------------------------------------------------------

const Call = Schema.Struct({ call: Schema.Int, tool: Schema.String });
const Early = Schema.fromJsonString(Schema.Struct({ early: Schema.Struct({ ...Call.fields, ended: Schema.Json }), pending: Schema.Array(Call).pipe(Schema.optionalKey) }));
const Pending = Schema.fromJsonString(Schema.Struct({ pending: Schema.Array(Call) }));
const Finished = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ finished: Schema.Struct({ ...Call.fields, isError: Schema.optionalKey(Schema.Boolean), text: Schema.Array(Schema.String).pipe(Schema.optionalKey), interrupted: Schema.optionalKey(Schema.Boolean) }) })) }));
const Count = Context.Reference<number>('test/mcp/count', { defaultValue: () => 0 });
const Jobs = Toolkit.make(
    Tool.make('work', { success: Schema.String }),
    Tool.make('await_work', { success: Schema.String }),
    Tool.make('set_count', { parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Int, dependencies: [Server.Handle] }),
    Tool.make('get_count', { success: Schema.Int, dependencies: [Server.Handle] }),
    Tool.make('ask_input', { success: Schema.String, failure: Schema.ErrorInstance(), dependencies: [McpSchema.McpRequestContext] }),
);
const Reserved = Toolkit.make(
    Tool.make('input_reserved', { parameters: Schema.Struct({ handle: Schema.String }), success: Schema.String }),
    Tool.make('output_reserved', { success: Schema.Struct({ notices: Schema.Array(Schema.String) }) }),
    Tool.make('admitted', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String }),
);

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
                set_count: ({ count }) => Server.Handle.use(({ set }) => set(Count, count)).pipe(Effect.as(count)),
                get_count: () => Server.Handle.use(({ get }) => get(Count)),
                ask_input: () => Effect.flatMap(McpSchema.McpRequestContext, ({ requestState }) => (requestState === undefined ? ToolCall.use(({ input }) => input(McpSchema.InputRequired.make({ requestState: 'draft approved' }))) : Effect.succeed(requestState))),
            }),
        ),
        Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist('count', Count, Schema.Int)))),
    );
    return { registrations, ended, started, done, waiting, finalized };
});

const begin = Effect.fnUntraced(function* (client: Effect.Success<ReturnType<typeof Fixtures.connected>>['client']) {
    const result = yield* client.callTool({ name: 'test_value', arguments: { value: 'started' } });
    const [line, value] = Fixtures.lines(result);
    assert.deepStrictEqual([result.isError, value], [false, 'started']);
    return yield* Effect.fromOption(Fixtures.issued(line));
});

const launch = Effect.fnUntraced(function* <E, R>(folder: string, app: Layer.Layer<never, E, R>) {
    const [ready, address] = yield* Effect.all([
        Deferred.make<void>(),
        Effect.scoped(
            Effect.gen(function* () {
                const listening = Context.get(yield* Layer.build(layerServer(createServer, { host: '127.0.0.1', port: 0 })), HttpServer.HttpServer);
                return yield* Effect.fromResult(Host.hostPortFromString(new URL(HttpServer.formatAddress(listening.address)).host));
            }),
        ),
    ]);
    vi.stubEnv('MCPFIXTURE_OUTPUT_DIR', folder);
    vi.stubEnv('MCPFIXTURE_STATE_DIR', folder);
    const serving = Cli.serve({
        manifest: { identifier: 'test.mcpfixture', version: '1.0.0' },
        instructions: [],
        settings: [],
        address: Option.some(address),
        descriptors: Option.none(),
        gracefulShutdownTimeout: Option.none(),
        provider: ConfigProvider.fromUnknown({}),
        app,
        ending: Deferred.succeed(ready, undefined).pipe(Effect.andThen(Effect.never)),
    }).pipe(Effect.provide(Stdio.layerTest({ args: Effect.succeed(['--output-dir', folder, '--state-dir', folder]) })));
    const server = yield* Effect.forkScoped(serving);
    yield* ready.pipe(Deferred.await, Effect.raceFirst(Fiber.join(server)));
    return `http://${Host.formatHostPort(address)}/`;
});
const connect = Effect.fnUntraced(function* (url: string) {
    const client = yield* McpClient.make({ name: 'fixture', version: '1.0.0' }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url, protocol: McpProtocol.v2026_07_28 })), Effect.provide([FetchHttpClient.layer, layerSecureRandom]));
    const tools = yield* client.listTools();
    return { call: (name: string, given: Record<string, Schema.Json>, requestState?: string) => Effect.fromOption(Array.findFirst(tools, (tool) => tool.name === name)).pipe(Effect.flatMap((tool) => client.callTool({ tool, arguments: given, requestState }))) };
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

describe('persistent handles', () => {
    it.live(
        'restores a handle value and the sealed request state after reopening the same persisted server',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const created = yield* Effect.scoped(
                Effect.gen(function* () {
                    const job = yield* jobs();
                    const url = yield* launch(folder, job.registrations);
                    const { call } = yield* connect(url);
                    const count = yield* call('set_count', { count: 17 });
                    const [line] = Fixtures.lines(count);
                    const handle = yield* Effect.fromOption(Fixtures.issued(line));
                    const asked = yield* Effect.flip(call('ask_input', { handle }));
                    const sealed = yield* Schema.decodeUnknownEffect(Schema.Struct({ reason: Schema.TaggedStruct('InputRequiredError', { result: Schema.Struct({ requestState: Schema.String }) }) }))(asked);
                    assert.deepStrictEqual([count.isError, Fixtures.lines(count)[1]], [false, '17']);
                    return { handle, sealed: sealed.reason.result.requestState };
                }),
            );
            const job = yield* jobs();
            const { call } = yield* connect(yield* launch(folder, job.registrations));
            const restored = yield* call('get_count', { handle: created.handle });
            const resumed = yield* call('ask_input', {}, created.sealed);
            assert.deepStrictEqual([restored.isError, Fixtures.lines(restored), resumed.isError, Fixtures.lines(resumed)], [false, ['17'], false, ['draft approved']]);
        }, Effect.provide(layer)),
    );

    it.live(
        'restores the interrupted detached call notice and consumes it once after shutdown and restart',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const job = yield* jobs();
                    const { call } = yield* connect(yield* launch(folder, job.registrations));
                    const first = yield* call('set_count', { count: 41 });
                    const started = yield* Effect.fromOption(Fixtures.issued(Fixtures.lines(first)[0]));
                    const detached = yield* Effect.forkChild(call('work', { handle: started }));
                    yield* job.started.pipe(Deferred.await, Effect.raceFirst(Fiber.join(detached)));
                    yield* Queue.offer(job.ended, 'shutdown pending');
                    assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(Fixtures.lines(yield* Fiber.join(detached))[0]), { early: { call: 2, tool: 'work', ended: 'shutdown pending' } });
                    return started;
                }),
            );
            const job = yield* jobs();
            const { call } = yield* connect(yield* launch(folder, job.registrations));
            const result = yield* call('get_count', { handle });
            const [line, count] = Fixtures.lines(result);
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(line), count], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, '41']);
            assert.deepStrictEqual(Fixtures.lines(yield* call('get_count', { handle })), ['41']);
        }, Effect.provide(layer)),
    );

    it.live(
        'recovers a running call as interrupted from an online SQLite snapshot of the server before shutdown',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const [folder, snapshot] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const job = yield* jobs();
                    const { call } = yield* connect(yield* launch(folder, job.registrations));
                    const first = yield* call('set_count', { count: 23 });
                    const started = yield* Effect.fromOption(Fixtures.issued(Fixtures.lines(first)[0]));
                    const detached = yield* Effect.forkChild(call('work', { handle: started }));
                    yield* job.started.pipe(Deferred.await, Effect.raceFirst(Fiber.join(detached)));
                    yield* Queue.offer(job.ended, 'snapshot pending');
                    assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(Fixtures.lines(yield* Fiber.join(detached))[0]), { early: { call: 2, tool: 'work', ended: 'snapshot pending' } });
                    const db = yield* Effect.acquireRelease(
                        Effect.sync(() => new DatabaseSync(path.join(folder, 'handles.sqlite'), { readOnly: true })),
                        (opened) => Effect.sync(() => opened.close()),
                    );
                    const statement = db.prepare('SELECT body FROM handles WHERE handle = ?');
                    const Stored = Schema.Struct({ body: Schema.fromJsonString(Schema.Struct({ running: Schema.Array(Call) })) });
                    yield* Effect.sync(() => Schema.decodeUnknownOption(Stored)(statement.get(started))).pipe(
                        Effect.filterOrFail(
                            (held) => Option.exists(held, ({ body }) => body.running.some(({ call: sequence, tool }) => sequence === 2 && tool === 'work')),
                            () => new Cause.NoSuchElementError(),
                        ),
                        Effect.retry({ schedule: Schedule.spaced('10 millis'), times: 100 }),
                    );
                    yield* Effect.promise(() => backup(db, path.join(snapshot, 'handles.sqlite')));
                    return started;
                }),
            );
            const job = yield* jobs();
            const { call } = yield* connect(yield* launch(snapshot, job.registrations));
            const [line, count] = Fixtures.lines(yield* call('get_count', { handle }));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(line), count], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, '23']);
            assert.deepStrictEqual(Fixtures.lines(yield* call('get_count', { handle })), ['23']);
        }, Effect.provide(layer)),
    );

    it.effect(
        'omits freshly allocated default fields when encoding a HandleRecord and restores them on decode',
        Effect.fnUntraced(function* () {
            const codec = Schema.fromJsonString(Server.HandleStore.Record);
            const idle = { state: {}, dropped: 0, notices: [], calls: 1, running: [] };
            const encoded = yield* Schema.encodeEffect(codec)(idle);
            assert.strictEqual(encoded, '{"calls":1}');
            assert.deepStrictEqual(yield* Schema.decodeEffect(codec)(encoded), idle);
        }),
    );

    it.live(
        'serves a JSON-RPC internal error and a 503 status for a failed application startup',
        Effect.fnUntraced(
            function* () {
                const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
                const url = yield* launch(folder, new Cause.IllegalArgumentError('fixture failed to open').pipe(Layer.effectDiscard));
                const answered = yield* HttpClientRequest.post(url).pipe(HttpClientRequest.bodyJsonUnsafe({ jsonrpc: '2.0', id: 47, method: 'ping' }), HttpClient.execute);
                const error = yield* Schema.decodeUnknownEffect(Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Literal(47), error: Schema.Struct({ code: Schema.Int, message: Schema.String }) }))(yield* answered.json);
                assert.strictEqual(error.error.code, -32_603);
                assert.include(error.error.message, 'fixture failed to open');
                assert.strictEqual((yield* HttpClient.get(url)).status, 503);
            },
            Effect.provide([layer, FetchHttpClient.layer]),
        ),
    );
});

describe('server declarations and configuration', () => {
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

    it.live(
        'reads a named HTTP server from disk and refuses a stdio-only entry as a URL',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const file = yield* fs.makeTempFileScoped({ suffix: '.json' });
            yield* fs.writeFileString(file, '{"mcpServers":{"notes":{"url":"http://localhost:8123/mcp","headers":{"x-fixture":"local"}},"draft":{"command":"echo","args":["draft"]}}}');
            const config = yield* ServerConfig.read(pathToFileURL(file));
            const url = yield* ServerConfig.serverUrl(pathToFileURL(file), 'notes');
            const absent = yield* Effect.flip(ServerConfig.serverUrl(pathToFileURL(file), 'draft'));
            assert.deepStrictEqual([url.href, config.mcpServers['notes']?.headers, config.mcpServers['draft']?.url], ['http://localhost:8123/mcp', { 'x-fixture': 'local' }, Option.none()]);
            assert.deepInclude(absent, { _tag: 'SearchError', reason: { _tag: 'Missing' }, query: Option.some('draft'), candidates: ['notes'] });
        }, Effect.provide(layer)),
    );
});
