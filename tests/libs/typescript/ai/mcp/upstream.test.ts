import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Annotations } from '@rasm/mcp/annotations';
import { PeerTools } from '@rasm/mcp/peer-tools';
import { Upstream } from '@rasm/mcp/upstream';
import { Peer } from '@rasm/rpc/transport/peer';
import { Array, Context, Duration, Effect, Exit, Formatter, Layer, Match, MutableRef, Number, Option, Queue, Ref, Schema, Scope, Stream, Struct, SubscriptionRef } from 'effect';
import { McpProtocol, McpSchema, McpServer, type McpTest, Tool, Toolkit } from 'effect/ai';
import { FetchHttpClient, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { type RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock, TestConsole } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [VALUES] --------------------------------------------------------------------------

const CHANGED = ['notifications/tools/list_changed', 'notifications/resources/list_changed', 'notifications/prompts/list_changed'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Echoed = Schema.Struct({ echoed: Schema.String });
const Ping = Toolkit.make(Tool.make('ping_peer', { success: Schema.String }));
const Tools = Toolkit.make(
    Tool.make('echo', { description: 'Echoes its value', parameters: Schema.Struct({ value: Schema.String }), success: Echoed }),
    Tool.make('secret', { description: 'Refused by the filter', success: Schema.String }),
    Tool.make('test_simple_text', { description: 'Shares a name with a tool of the server', success: Schema.String }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStaleCall = Schema.is(Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Union([Schema.Int, Schema.String]), method: Schema.Literal('tools/call'), params: Schema.Struct({ name: Schema.Literal('ephemeral') }) }));
const isTemplateListCall = Schema.is(Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Union([Schema.Int, Schema.String]), method: Schema.Literal('resources/templates/list'), params: Schema.optionalKey(Schema.Struct({ cursor: Schema.optionalKey(Schema.String) })) }));
const isToolListCall = Schema.is(Schema.Struct({ method: Schema.Literal('tools/list') }));
const echoed = ({ structuredContent }: { readonly structuredContent?: unknown }) => Schema.decodeUnknownOption(Echoed)(structuredContent);
const takeNotifications = (client: McpTest.Client) => Effect.map(Queue.clear(client.notifications), (notifications) => Array.dedupe(Array.map(notifications, Struct.get('method'))).toSorted());
const hasEntries = (client: McpTest.Client) =>
    Effect.all([
        Effect.map(SampleServer.names(client), Array.contains('echo')),
        Effect.map(client.listResources(), ({ resources }) => resources.some(({ uri }) => uri === 'upstream://note')),
        Effect.map(client.listResourceTemplates(), ({ resourceTemplates }) => resourceTemplates.some(({ name }) => name === 'item')),
        Effect.map(client.listPrompts(), ({ prompts }) => prompts.some(({ name }) => name === 'greet')),
    ]);

// --- [FIXTURES] ------------------------------------------------------------------------

const HOST: { readonly token: string; readonly available: boolean; readonly outage: boolean; readonly hang?: () => void } = { token: 'first', available: true, outage: false };
const UNSEEN = { rejected: 0, stale: 0, invalid: 0, refused: 0 };
const registrations = Layer.mergeAll(
    McpServer.toolkit(Tools).pipe(Layer.provide(Tools.toLayer({ echo: ({ value }) => Effect.succeed({ echoed: value }), secret: () => Effect.succeed('secret'), test_simple_text: () => Effect.succeed('upstream') }))),
    ...Array.map(
        [
            ['extra-note', 'unused note'],
            ['note', 'upstream note'],
        ] as const,
        ([name, text]) => Layer.effectDiscard(McpServer.registerResource({ uri: `upstream://${name}`, name, mimeType: 'text/plain', content: Effect.succeed(text) })),
    ),
    Layer.effectDiscard(McpServer.registerResource`upstream://items/${McpSchema.param('id', Schema.String)}`({ name: 'item', mimeType: 'text/plain', completion: { id: () => Effect.succeed(['apple', 'apricot', 'banana']) }, content: (_, id) => Effect.succeed(`item ${id}`) })),
    Layer.effectDiscard(
        McpServer.McpServer.use((server) =>
            server.addResourceTemplate({
                template: McpSchema.ResourceTemplate.make({ uriTemplate: 'upstream://files/{+path}', name: 'file', mimeType: 'text/plain' }),
                annotations: Context.empty(),
                routerPath: 'upstream:://files/*',
                completions: { path: () => Effect.succeed(McpSchema.CompleteResult.make({ completion: { values: ['docs/guide.md'] } })) },
                handle: (uri) => Effect.succeed(McpSchema.ReadResourceResult.make({ contents: [McpSchema.TextResourceContents.make({ uri, mimeType: 'text/plain', text: `file ${uri}` })] })),
            }),
        ),
    ),
    Layer.effectDiscard(McpServer.registerPrompt({ name: 'farewell', parameters: { who: Schema.String }, content: ({ who }) => Effect.succeed(`goodbye ${who}`) })),
    Layer.effectDiscard(McpServer.registerPrompt({ name: 'greet', parameters: { who: Schema.String }, completion: { who: () => Effect.succeed(['world', 'wide']) }, content: ({ who }) => Effect.succeed(`hello ${who}`) })),
);

const connectProxy = Effect.fnUntraced(function* (
    protocol: McpProtocol.ProtocolAdapter,
    {
        presence = Stream.succeed(true),
        filters = { tools: { deny: ['secret', 'test_simple_text'] } },
        prefix = '',
        onCall,
        annotations,
        refreshInterval = Duration.infinity,
        rejectStatus = 401,
        paginateTemplates = false,
    }: Pick<Parameters<typeof Upstream.http>[0], 'filters' | 'prefix' | 'onCall' | 'annotations'> & { readonly presence?: Stream.Stream<boolean>; readonly refreshInterval?: Duration.Input; readonly rejectStatus?: 401 | 403; readonly paginateTemplates?: boolean } = {},
) {
    const path = '/mcp';
    const upstream = new URL(path, 'http://upstream.test');
    const host = MutableRef.make(HOST);
    const seen = MutableRef.make(UNSEEN);
    const count = (kind: keyof typeof UNSEEN) => {
        MutableRef.update(seen, (held) => ({ ...held, [kind]: held[kind] + 1 }));
    };
    const guarded = HttpRouter.middleware((next) => Effect.flatMap(HttpServerRequest.HttpServerRequest, ({ headers }) => (headers['authorization'] === `Bearer ${MutableRef.get(host).token}` ? next : Effect.sync(() => count('rejected')).pipe(Effect.as(HttpServerResponse.empty({ status: rejectStatus }))))), {
        global: true,
    });
    const available = Effect.sync(() => MutableRef.get(host).available);
    const ephemeral = McpServer.toolSource({
        owns: (name) => name === 'ephemeral',
        list: Effect.map(available, (show) => (show ? [McpSchema.Tool.make({ name: 'ephemeral', inputSchema: { type: 'object', properties: {} } })] : [])),
        call: () => Effect.flatMap(available, (show) => (show ? Effect.succeed(McpSchema.CallToolResult.make({ content: [McpSchema.TextContent.make({ text: 'available' })] })) : McpSchema.InvalidParams.make({ message: 'entry no longer available' }))),
    });
    const built = Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(Layer.merge(McpServer.layerHttp({ name: 'upstream', version: '1.0.0', path, protocols: [protocol], registrations: Layer.merge(registrations, ephemeral) }).pipe(Layer.provideMerge(McpServer.McpServer.layer)), guarded), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    ).pipe(Effect.map(Struct.get('handler')));
    const handler = MutableRef.make(yield* built);
    const answer = Match.type<typeof HOST & { readonly request: Request; readonly body: unknown; readonly paginateTemplates: boolean }>().pipe(
        Match.when({ hang: Match.defined, body: isToolListCall }, ({ hang }) => {
            hang();
            return Promise.withResolvers<Response>().promise;
        }),
        Match.when({ outage: true }, () => {
            count('refused');
            return new Response(null, { status: 500 });
        }),
        Match.when({ paginateTemplates: true, body: isTemplateListCall }, ({ body: { id, params } }) =>
            Response.json({ jsonrpc: '2.0', id, result: params?.cursor === 'p2' ? { resourceTemplates: [{ uriTemplate: 'upstream://page-two/{id}', name: 'page-two' }] } : { resourceTemplates: [{ uriTemplate: 'upstream://page-one/{id}', name: 'page-one' }], nextCursor: 'p2' } }),
        ),
        Match.when({ available: false, body: isStaleCall }, ({ body: { id } }) => {
            count('invalid');
            return Response.json({ jsonrpc: '2.0', id, error: { code: -32_602, message: 'entry no longer available' } });
        }),
        Match.orElse(({ request }) => MutableRef.get(handler)(request)),
    );
    const proxy = Upstream.layer(Upstream.http({ key: upstream.href, endpoint: Effect.sync(() => ({ url: upstream, headers: { authorization: `Bearer ${MutableRef.get(host).token}` } })), refreshInterval, filters, presence, prefix, onCall, annotations })).pipe(
        Layer.provide([
            FetchHttpClient.layer,
            Layer.succeed(FetchHttpClient.Fetch, async (input, init) => {
                const request = new Request(input, init);
                const body: unknown = request.method === 'POST' ? await request.clone().json() : undefined;
                const response = await answer({ ...MutableRef.get(host), paginateTemplates, request, body });
                MutableRef.update(seen, (held) => ({ ...held, stale: held.stale + (response.status === 404 ? 1 : 0) }));
                return response;
            }),
            layerSecureRandom,
        ]),
    );
    const { client } = yield* SampleServer.connect(proxy);
    yield* SampleServer.awaitListing(client, Effect.all([client.listResources(), client.listPrompts()]), ([{ resources }, { prompts }]) => resources.some(({ uri }) => uri === 'upstream://note') && prompts.some(({ name }) => name === `${prefix}greet`));
    return { client, change: (next: Partial<typeof HOST>) => Effect.sync(() => MutableRef.update(host, (held) => ({ ...held, ...next }))), seen: Effect.sync(() => MutableRef.get(seen)), restart: Effect.map(built, (next) => MutableRef.set(handler, next)) };
});

const ping = (identity: string) =>
    RpcTest.makeClient(PeerTools).pipe(
        Effect.provide(PeerTools.toolkit(Ping).pipe(Layer.provide(Ping.toLayer({ ping_peer: () => Effect.succeed(identity) })))),
        Effect.map((client) => new Peer<RpcGroup.Rpcs<typeof PeerTools>, string>({ key: `peer:${identity}`, identity, requests: new Set(PeerTools.requests.keys()), client, disconnect: () => Effect.void })),
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe.each([McpProtocol.v2025_11_25, McpProtocol.v2026_07_28])('upstream speaking $protocolVersion', (protocol) => {
    it.live(
        'forwards template and prompt completions and the prompt argument',
        Effect.fnUntraced(function* () {
            const { client } = yield* connectProxy(protocol);
            const completed = yield* Effect.all([
                client.complete({ ref: { type: 'ref/resource', uri: 'upstream://items/{id}' }, argument: { name: 'id', value: 'ap' } }),
                client.complete({ ref: { type: 'ref/resource', uri: 'upstream://files/{+path}' }, argument: { name: 'path', value: 'gu' } }),
                client.complete({ ref: { type: 'ref/prompt', name: 'greet' }, argument: { name: 'who', value: 'wo' } }),
            ]);
            const greeted = yield* client.getPrompt({ name: 'greet', arguments: { who: 'there' } });
            assert.deepStrictEqual(
                Array.map(completed, ({ completion }) => completion.values.toSorted()),
                [['apple', 'apricot'], ['docs/guide.md'], ['world']],
            );
            assert.deepStrictEqual(greeted.messages, [{ role: 'user', content: { type: 'text', text: 'hello there' } }]);
        }),
    );
});

describe('upstream session', () => {
    it.live(
        'forwards static and templated resource reads under their requested URI',
        Effect.fnUntraced(function* () {
            const { client } = yield* connectProxy(McpProtocol.v2025_11_25);
            const read = yield* Effect.forEach(['upstream://note', 'upstream://items/apple', 'upstream://files/docs/guide.md'], (uri) => client.readResource({ uri }));
            assert.deepStrictEqual(
                Array.map(Array.flatMap(read, Struct.get('contents')), (content) => [content.uri, 'text' in content ? content.text : undefined]),
                [
                    ['upstream://note', 'upstream note'],
                    ['upstream://items/apple', 'item apple'],
                    ['upstream://files/docs/guide.md', 'file upstream://files/docs/guide.md'],
                ],
            );
        }),
    );

    it.live(
        'lists the templates of every page the upstream answers',
        Effect.fnUntraced(function* () {
            const { client } = yield* connectProxy(McpProtocol.v2025_11_25, { paginateTemplates: true });
            const { resourceTemplates } = yield* client.listResourceTemplates();
            assert.deepStrictEqual(
                resourceTemplates
                    .filter(({ uriTemplate }) => uriTemplate.startsWith('upstream://'))
                    .map(Struct.get('name'))
                    .toSorted(),
                ['page-one', 'page-two'],
            );
        }),
    );

    it.live(
        'prefixes tool and prompt names, filters non-tool entries, and invokes the selected upstream hook before each call',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const { client } = yield* connectProxy(McpProtocol.v2025_11_25, {
                prefix: 'remote_',
                filters: { tools: { deny: ['secret'] }, resources: { deny: ['upstream://extra-note'] }, resourceTemplates: { deny: ['upstream://files/{+path}'] }, prompts: { deny: ['farewell'] } },
                onCall: Ref.update(calls, Number.increment),
            });
            const [tools, resources, templates, prompts] = yield* Effect.all([SampleServer.names(client), client.listResources(), client.listResourceTemplates(), client.listPrompts()]);
            assert.deepStrictEqual(
                [
                    tools.filter((name) => name.startsWith('remote_')).toSorted(),
                    resources.resources.filter(({ uri }) => uri.startsWith('upstream://')).map(Struct.get('uri')),
                    templates.resourceTemplates.filter(({ uriTemplate }) => uriTemplate.startsWith('upstream://')).map(Struct.get('uriTemplate')),
                    prompts.prompts.map(Struct.get('name')),
                    yield* Ref.get(calls),
                ],
                [['remote_echo', 'remote_ephemeral', 'remote_test_simple_text'], ['upstream://note'], ['upstream://items/{id}'], ['remote_greet'], 0],
            );
            const result = yield* client.callTool({ name: 'remote_echo', arguments: { value: 'prefixed' } });
            assert.deepStrictEqual([echoed(result), yield* Ref.get(calls)], [Option.some({ echoed: 'prefixed' }), 1]);
            const prompt = yield* client.getPrompt({ name: 'remote_greet', arguments: { who: 'reader' } });
            assert.deepStrictEqual(prompt.messages, [{ role: 'user', content: { type: 'text', text: 'hello reader' } }]);
            assert.strictEqual(yield* Ref.get(calls), 1);
        }),
    );

    it.live.each([
        { label: 'allowed pattern', filter: { allow: [/^ec/v] }, expected: ['echo'] },
        { label: 'denied pattern over allowed name', filter: { allow: ['echo', 'secret'], deny: [/^s/v] }, expected: ['echo'] },
        { label: 'empty allow list', filter: { allow: [] }, expected: [] },
    ] as const)(
        'retains exactly the matching upstream tools under $label and refuses the denied tool',
        Effect.fnUntraced(function* ({ filter, expected }) {
            const { client } = yield* connectProxy(McpProtocol.v2025_11_25, { filters: { tools: filter } });
            const shown = yield* SampleServer.names(client);
            const refused = yield* Effect.flip(client.callTool({ name: 'secret', arguments: {} }));
            assertInstanceOf(refused, McpSchema.McpErrorBase);
            assert.deepStrictEqual([Array.filter(shown, (name) => name === 'echo' || name === 'secret' || name === 'ephemeral').toSorted(), refused.code], [expected, -32_602]);
        }),
    );

    it.live.each([
        { stated: 'the limit its gateway states', annotations: Context.make(Annotations.ResultLimit, 1200), meta: { 'anthropic/maxResultSizeChars': 1200 } },
        { stated: 'what the upstream says of it alone', annotations: undefined, meta: undefined },
    ])(
        'lists a proxied tool with $stated',
        Effect.fnUntraced(function* ({ annotations, meta }) {
            const { client } = yield* connectProxy(McpProtocol.v2025_11_25, { annotations });
            const { tools } = yield* client.listTools();
            assert.deepStrictEqual(
                Array.map(
                    Array.filter(tools, ({ name }) => name === 'echo'),
                    ({ _meta }) => _meta,
                ),
                [meta],
            );
        }),
    );

    it.live(
        'answers a tool sharing a name with a tool of the server from the server, and reports the name once over two listings',
        Effect.fnUntraced(function* () {
            const { client, change } = yield* connectProxy(McpProtocol.v2026_07_28, { filters: { tools: { deny: ['secret'] } } });
            assert.deepStrictEqual(Array.last(SampleServer.lines(yield* client.callTool({ name: 'test_simple_text', arguments: {} }))), Option.some(SampleServer.TEXT));
            yield* change({ available: false });
            yield* client.callTool({ name: 'ephemeral', arguments: {} });
            yield* SampleServer.awaitListing(client, SampleServer.names(client), (names) => !names.includes('ephemeral'));
            const [, ...reports] = Formatter.format(yield* TestConsole.logLines).split('unregistered, held by this server');
            assert.strictEqual(reports.length, 1);
            assert.include(reports[0], 'test_simple_text');
        }, Effect.provide(TestConsole.layer)),
    );

    it.effect('hides the tool, resource, template, and prompt an upstream offers while it is absent, with each kind of list_changed, and lists them again when it returns', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const present = yield* SubscriptionRef.make(true);
                const { client } = yield* connectProxy(McpProtocol.v2025_11_25, { presence: SubscriptionRef.changes(present) });
                assert.deepStrictEqual(yield* hasEntries(client), [true, true, true, true]);
                yield* settle;
                yield* takeNotifications(client);
                yield* SubscriptionRef.set(present, false);
                yield* settle;
                assert.deepStrictEqual([yield* takeNotifications(client), yield* hasEntries(client)], [CHANGED.toSorted(), [false, false, false, false]]);
                yield* SubscriptionRef.set(present, true);
                yield* settle;
                assert.deepStrictEqual([yield* takeNotifications(client), yield* hasEntries(client)], [CHANGED.toSorted(), [true, true, true, true]]);
            }),
        ),
    );

    it.effect('logs nothing of an upstream it is listing when it stops', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* () {
                const own = yield* Effect.flatMap(Effect.scope, (scope) => Scope.fork(scope));
                const { change } = yield* connectProxy(McpProtocol.v2025_11_25, { refreshInterval: Duration.seconds(1) }).pipe(Scope.provide(own));
                const asked = Promise.withResolvers<void>();
                yield* change({ hang: asked.resolve });
                yield* TestClock.adjust(Duration.seconds(1));
                yield* Effect.promise(() => asked.promise);
                yield* Scope.close(own, Exit.void);
                assert.deepStrictEqual(yield* TestConsole.logLines, []);
            }),
        ),
    );

    it.live.each([401, 403] as const)(
        'reconnects with the current header and answers the call when the upstream refuses the old token with %d',
        Effect.fnUntraced(function* (rejectStatus) {
            const { client, change, seen } = yield* connectProxy(McpProtocol.v2025_11_25, { rejectStatus });
            yield* change({ token: 'second' });
            const called = yield* client.callTool({ name: 'echo', arguments: { value: 'again' } });
            assert.deepStrictEqual([echoed(called), (yield* seen).rejected > 0], [Option.some({ echoed: 'again' }), true]);
        }),
    );

    it.live(
        'opens a new session and answers the call when the upstream restarted and no longer holds its session',
        Effect.fnUntraced(function* () {
            const { client, restart, seen } = yield* connectProxy(McpProtocol.v2025_11_25);
            yield* restart;
            assert.deepStrictEqual([echoed(yield* client.callTool({ name: 'echo', arguments: { value: 'after' } })), (yield* seen).stale > 0], [Option.some({ echoed: 'after' }), true]);
        }),
    );

    it.effect('preserves the prior upstream listing when a scheduled refresh fails', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const { client, change, seen } = yield* connectProxy(McpProtocol.v2025_11_25, { refreshInterval: Duration.seconds(1) });
                yield* settle;
                yield* change({ outage: true });
                yield* TestClock.adjust(Duration.seconds(2));
                yield* settle;
                assert.isAbove((yield* seen).refused, 0);
                assert.include(yield* SampleServer.names(client), 'echo');
                yield* change({ outage: false });
                assert.deepStrictEqual(echoed(yield* client.callTool({ name: 'echo', arguments: { value: 'kept' } })), Option.some({ echoed: 'kept' }));
            }),
        ),
    );

    it.live(
        'refreshes a stale upstream tool listing after an invalid-parameters response',
        Effect.fnUntraced(function* () {
            const { client, change, seen } = yield* connectProxy(McpProtocol.v2026_07_28);
            const initial = yield* client.callTool({ name: 'ephemeral', arguments: {} });
            const [line, value] = SampleServer.lines(initial);
            const handle = yield* Effect.fromOption(SampleServer.readHandle(line));
            assert.deepStrictEqual([initial.isError === true, value], [false, 'available']);
            yield* change({ available: false });
            const refused = yield* client.callTool({ name: 'ephemeral', arguments: { handle } });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), (yield* seen).invalid], [true, ['entry no longer available'], 1]);
            const updated = yield* SampleServer.awaitListing(client, SampleServer.names(client), (names) => !names.includes('ephemeral'));
            assert.include(updated, 'echo');
            const absent = yield* Effect.flip(client.callTool({ name: 'ephemeral', arguments: { handle } }));
            assertInstanceOf(absent, McpSchema.McpErrorBase);
            assert.strictEqual(absent.code, -32_602);
        }),
    );

    it.effect('serves a healthy peer beside one whose tool listing fails', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const broken = { key: 'peer:Broken', identity: 'Broken', serves: () => true, client: { 'tools/list': () => Effect.fail({ message: 'peer crashed' }), 'tools/call': () => Effect.fail({ message: 'peer crashed' }) } };
                const { client } = yield* SampleServer.connect(Upstream.layer(Upstream.peers(Stream.succeed([broken, yield* ping('Alpha')]))));
                yield* settle;
                assert.deepStrictEqual(Array.last(SampleServer.lines(yield* client.callTool({ name: 'ping_peer', arguments: {} }))), Option.some('Alpha'));
            }),
        ),
    );

    it.live.each(['2025-06-18', '2025-11-25', '2026-07-28'])(
        'ends a call held over many listings of a child process speaking %s, and leaves no other process running',
        Effect.fnUntraced(
            function* (version) {
                const [spawner, running] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, Ref.make(0)]);
                const counted = ChildProcessSpawner.make((command) => Effect.tap(spawner.spawn(command), () => Effect.acquireRelease(Ref.update(running, Number.increment), () => Ref.update(running, Number.decrement))));
                yield* Effect.scoped(
                    Effect.gen(function* () {
                        const command = ChildProcess.make(process.execPath, [fileURLToPath(import.meta.resolve('#/sample-upstream')), version]);
                        const { client } = yield* SampleServer.connect(Upstream.layer(Upstream.stdio({ command, refreshInterval: '5 millis' })).pipe(Layer.provide(Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, counted))));
                        yield* SampleServer.awaitListing(client, SampleServer.names(client), Array.contains('hold'));
                        const { content } = yield* SampleServer.withDeadline(client.callTool({ name: 'hold', arguments: {} }), 'the held call never ends');
                        assert.deepStrictEqual([Array.last(SampleServer.lines({ content })), yield* Ref.get(running)], [Option.some('released'), 1]);
                    }),
                );
                assert.strictEqual(yield* Ref.get(running), 0);
            },
            Effect.scoped,
            Effect.provide(layer),
        ),
    );

    it.effect('calls the source stated first of two offering one tool, where no route chooses', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const { client } = yield* SampleServer.connect(Upstream.layer([Upstream.peers(Stream.succeed([yield* ping('Alpha')])), Upstream.peers(Stream.succeed([yield* ping('Beta')]))]));
                yield* settle;
                assert.deepStrictEqual(Array.last(SampleServer.lines(yield* client.callTool({ name: 'ping_peer', arguments: {} }))), Option.some('Alpha'));
            }),
        ),
    );
});
