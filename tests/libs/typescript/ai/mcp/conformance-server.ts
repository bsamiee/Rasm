import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Upstream } from '@rasm/mcp/client/upstream';
import { HandleStore } from '@rasm/mcp/handle-store.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Resource } from '@rasm/mcp/resource';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Duration, Effect, Layer, MutableRef, Option, Path, Predicate, Record, Ref, Schema, Stream, String, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import { McpProtocol, McpSchema, McpServer, McpTest, Tool, Toolkit } from 'effect/ai';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Host } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

type Settings = Omit<Parameters<typeof Server.make>[0], 'implementation'>;
type ProxyOptions = Pick<Parameters<typeof Upstream.fromHttp<string, Error, never>>[0], 'presence' | 'filters' | 'prefix' | 'onCall'>;

interface Message {
    readonly jsonrpc: '2.0';
    readonly id?: string | number;
    readonly method?: string;
    readonly params?: Record.ReadonlyRecord<string, unknown>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==';
const TEXT = 'This is a simple text response for testing.';
const MIXED = { text: 'Multiple content types test:', uri: 'test://mixed-content-resource', json: '{"test":"data","value":123}' } as const;
const STEPS = [0, 50, 100] as const;
const IDS = ['beta', 'opal', 'alpha'] as const;
const STATE = 'asked once';
const PATH = '/mcp';
const UPSTREAM = new URL(PATH, 'http://upstream.test');
const ENDPOINT = 'http://localhost/';
const MANIFEST = { name: 'test', version: '1.2.3', description: 'Conformance fixture' } as const;
const INSTRUCTIONS = { stated: 'Specifiers come from results', shown: 'Simple text answers at once', hidden: 'Hidden tools stay unmentioned' } as const;
const CLIENT = { name: 'conformance-client', version: '1.0.0' } as const;
const SESSION = 'Mcp-Session-Id';
const SETTINGS = { retention: Duration.minutes(1), limit: 64, within: Duration.minutes(1) } as const;
const SETTLED = Duration.seconds(5);
const PEER_LABEL = 'mcp in Upstream';
const PROXY_DEFAULTS = { presence: Stream.succeed(true), filters: { tools: { deny: ['secret'] } }, prefix: '' } satisfies ProxyOptions;
const ROUTED: Record.ReadonlyRecord<string, string> = { 'resources/read': 'uri', 'tools/call': 'name', 'prompts/get': 'name' };

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Meta = Schema.Struct({ _meta: Schema.Record(Schema.String, Schema.Unknown) });
const Weather = Schema.Struct({ temperature: Schema.Finite, conditions: Schema.String });
const Templated = Schema.Struct({ id: Schema.String, templateTest: Schema.Literal(true), data: Schema.String, version: Schema.Int });
const Valued = Schema.Struct({ value: Schema.String });
const Echoing = Schema.Struct({ echoed: Schema.String });
const Lined = Schema.Struct({ type: Schema.Literal('text'), text: Schema.String });
const readLine = Schema.decodeUnknownOption(Lined);
const Block = Schema.Struct({ type: Schema.String, text: Schema.optionalKey(Schema.String) });
const Called = Schema.Struct({ result: Schema.Struct({ content: Schema.Array(Block), isError: Schema.optionalKey(Schema.Boolean), structuredContent: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)) }) });
const StaleCall = Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Union([Schema.Int, Schema.String]), method: Schema.Literal('tools/call'), params: Schema.Struct({ name: Schema.Literal('ephemeral') }) });
const Issued = Schema.fromJsonString(Schema.Struct({ handle: Schema.String.check(Schema.isUUID(7)) }));
const Tools = Toolkit.make(
    Tool.make('echo', { description: 'Echoes its value', parameters: Valued, success: Echoing }),
    Tool.make('secret', { description: 'Refused by the filter', success: Schema.String }),
    Tool.make('test_simple_text', { description: 'Shares a name with a tool of the server', success: Schema.String }),
);
const Served = Toolkit.make(
    Tool.make('test_simple_text', { description: 'Returns simple text', success: Schema.String }).annotate(Tool.Readonly, true).annotate(Server.Instructions, [INSTRUCTIONS.shown]),
    Tool.make('test_value', { description: 'Returns the value it is given', parameters: Valued, success: Schema.String }).annotate(Tool.Readonly, true),
    Tool.make('test_image_content', { description: 'Returns an image' }).annotate(Tool.Readonly, true),
    Tool.make('test_embedded_resource', { description: 'Returns an embedded resource' }).annotate(Tool.Readonly, true),
    Tool.make('test_multiple_content_types', { description: 'Returns text, an image, and an embedded resource' }).annotate(Tool.Readonly, true),
    Tool.make('test_structured', { description: 'Returns a structured result', success: Weather }).annotate(Tool.Readonly, true),
    Tool.make('test_error_handling', { description: 'Fails on every call', success: Schema.String, failure: Schema.ErrorInstance() }).annotate(Tool.Readonly, true),
    Tool.make('test_hidden', { description: 'Hidden from every caller', success: Schema.String }).annotate(Tool.Readonly, true).annotate(Server.Visibility, Effect.succeed(false)).annotate(Server.Instructions, [INSTRUCTIONS.hidden]),
    Tool.make('test_tool_with_progress', { description: 'Reports progress in three steps', success: Schema.String }).annotate(Tool.Readonly, true),
    Tool.make('test_input', { description: 'Asks for client input, then answers with the state it sealed', success: Schema.String, failure: Schema.ErrorInstance(), dependencies: [McpSchema.McpRequestContext] }).annotate(Tool.Readonly, true),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Probe extends Context.Service<Probe>()('@rasm/test-mcp/conformance-server/Probe', {
    make: Effect.gen(function* () {
        const [calls, watched, versions] = yield* Effect.all([Ref.make<readonly string[]>([]), SubscriptionRef.make('open'), SubscriptionRef.make<Record.ReadonlyRecord<string, number>>({})]);
        return { calls, watched, versions };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const app = ({ calls, watched, versions }: Probe['Service']) => {
    const called = <A, E, R>(name: string, answer: Effect.Effect<A, E, R>) => calls.pipe(Ref.update(Array.append(name)), Effect.andThen(answer));
    const image = McpSchema.ImageContent.make({ data: Uint8Array.fromBase64(PNG), mimeType: 'image/png' });
    const added = (name: string, blocks: readonly McpSchema.ContentBlock[]) =>
        called(
            name,
            ToolCall.use(({ add }) => Effect.forEach(blocks, add, { discard: true })),
        );
    return Layer.effectDiscard(ToolCall.register(Served)).pipe(
        Layer.provide(
            Served.toLayer({
                test_simple_text: () => called('test_simple_text', Effect.succeed(TEXT)),
                test_value: ({ value }) => called('test_value', Effect.succeed(value)),
                test_image_content: () => added('test_image_content', [image]),
                test_embedded_resource: () => added('test_embedded_resource', [McpSchema.EmbeddedResource.make({ resource: McpSchema.TextResourceContents.make({ uri: 'test://embedded-resource', mimeType: 'text/plain', text: 'This is an embedded resource content.' }) })]),
                test_multiple_content_types: () => added('test_multiple_content_types', [McpSchema.TextContent.make({ text: MIXED.text }), image, McpSchema.EmbeddedResource.make({ resource: McpSchema.TextResourceContents.make({ uri: MIXED.uri, mimeType: 'application/json', text: MIXED.json }) })]),
                test_structured: () => called('test_structured', Effect.succeed({ temperature: 22.5, conditions: 'Partly cloudy' })),
                test_error_handling: () => called('test_error_handling', Effect.fail(new Cause.IllegalArgumentError('This tool intentionally returns an error for testing'))),
                test_hidden: () => called('test_hidden', Effect.succeed(TEXT)),
                test_tool_with_progress: () =>
                    called(
                        'test_tool_with_progress',
                        Stream.fromIterable(STEPS).pipe(
                            ToolCall.progress((progress) => ({ progress, total: 100 })),
                            Stream.runDrain,
                            Effect.as('done'),
                        ),
                    ),
                test_input: Effect.fnUntraced(function* () {
                    const [{ requestState }, { input }] = yield* Effect.all([McpSchema.McpRequestContext, ToolCall]);
                    return yield* called('test_input', UndefinedOr.match(requestState, { onUndefined: () => input(McpSchema.InputRequired.make({ requestState: STATE })), onDefined: Effect.succeed }));
                }),
            }),
        ),
        Layer.merge(
            Layer.effectDiscard(
                Effect.gen(function* () {
                    yield* Resource.register({ name: 'static-text', description: 'Static text resource for suite', mimeType: 'text/plain', schema: Schema.String, changes: Stream.empty, content: Effect.succeed('This is the content of the static text resource.') });
                    yield* Resource.register({ name: 'static-binary', description: 'Static binary resource for suite', mimeType: 'image/png', schema: Schema.Uint8Array, changes: Stream.empty, content: Effect.succeed(Uint8Array.fromBase64(PNG)) });
                    yield* Resource.register({ name: 'watched-resource', description: 'Resource whose value changes', mimeType: 'text/plain', schema: Schema.String, changes: SubscriptionRef.changes(watched), content: SubscriptionRef.get(watched) });
                    yield* Resource.register`template/${McpSchema.param('id', Schema.String)}/data`({
                        name: 'template',
                        description: 'Resource template with one variable',
                        schema: Templated,
                        changes: SubscriptionRef.changes(versions),
                        completion: { id: () => Effect.succeed([...IDS]) },
                        content: (_, id) => SubscriptionRef.get(versions).pipe(Effect.map((held) => ({ id, templateTest: true as const, data: `Data for ID: ${id}`, version: held[id] ?? 0 }))),
                    });
                }),
            ),
        ),
    );
};

const registrations = Layer.mergeAll(
    McpServer.toolkit(Tools).pipe(Layer.provide(Tools.toLayer({ echo: ({ value }) => Effect.succeed({ echoed: value }), secret: () => Effect.succeed('secret'), test_simple_text: () => Effect.succeed('upstream') }))),
    Layer.effectDiscard(McpServer.registerResource({ uri: 'upstream://extra-note', name: 'extra-note', mimeType: 'text/plain', content: Effect.succeed('unused note') })),
    Layer.effectDiscard(McpServer.registerResource({ uri: 'upstream://note', name: 'note', mimeType: 'text/plain', content: Effect.succeed('upstream note') })),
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

const upstream = (protocol: McpProtocol.ProtocolAdapter, { token, rejected, available }: { readonly token: MutableRef.MutableRef<string>; readonly rejected: MutableRef.MutableRef<number>; readonly available: MutableRef.MutableRef<boolean> }) => {
    const guarded = HttpRouter.middleware((next) => Effect.flatMap(HttpServerRequest.HttpServerRequest, ({ headers }) => (headers['authorization'] === `Bearer ${MutableRef.get(token)}` ? next : Effect.sync(() => MutableRef.increment(rejected)).pipe(Effect.as(HttpServerResponse.empty({ status: 401 }))))), {
        global: true,
    });
    const ephemeral = McpServer.toolSource({
        owns: (name) => name === 'ephemeral',
        list: Effect.sync(() => MutableRef.get(available)).pipe(Effect.map((show) => (show ? [McpSchema.Tool.make({ name: 'ephemeral', inputSchema: { type: 'object', properties: {} } })] : []))),
        call: () => Effect.sync(() => MutableRef.get(available)).pipe(Effect.flatMap((show) => (show ? Effect.succeed(McpSchema.CallToolResult.make({ content: [McpSchema.TextContent.make({ text: 'available' })] })) : McpSchema.InvalidParams.make({ message: 'entry no longer available' })))),
    });
    return Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(Layer.merge(McpServer.layerHttp({ name: 'upstream', version: '1.0.0', path: PATH, protocols: [protocol], registrations: Layer.merge(registrations, ephemeral) }).pipe(Layer.provideMerge(McpServer.McpServer.layer)), guarded), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );
};

const hosted = Effect.fnUntraced(function* (bound: string, settings: Partial<Settings> = {}) {
    const [probe, name, address] = yield* Effect.all([Probe.make, Server.scheme(MANIFEST.name), Effect.fromResult(Host.hostPortFromString(bound))]);
    return {
        probe,
        layer: Server.routes({ ...MANIFEST, name }, { ...SETTINGS, ...settings, address, hosts: ['mcp.example'], instructions: [INSTRUCTIONS.stated, INSTRUCTIONS.shown, INSTRUCTIONS.stated] }, app(probe)).pipe(
            Layer.provide([McpServer.McpServer.layer, HandleStore.layer]),
            Layer.provide([layerAead, layerSecureRandom, HttpServer.layerServices, layer, Path.layer]),
        ),
    };
});
const messages = (response: Response) =>
    Effect.promise(() => response.text()).pipe(
        Effect.filterOrFail(
            () => response.status === 200,
            () => new Cause.IllegalArgumentError(`Expected HTTP 200, received ${response.status}`),
        ),
        Effect.flatMap((text) => Effect.forEach(response.headers.get('content-type')?.includes('text/event-stream') === true ? text.split('\n').values().filter(String.startsWith('data: ')).map(String.slice('data: '.length)) : [text].filter(String.isNonEmpty), (record) => Schema.decodeEffect(Json)(record))),
    );

const names = (client: McpTest.Client) => Effect.map(client.listTools(), ({ tools }) => Array.map(tools, Struct.get('name')));
const relisted = <A, E>(client: McpTest.Client, read: Effect.Effect<A, E>, done: Predicate.Predicate<A>) =>
    Stream.concat(Stream.succeed('initial'), Stream.fromQueue(client.notifications).pipe(Stream.map(Struct.get('method')), Stream.filter(String.endsWith('/list_changed')))).pipe(
        Stream.mapEffect(() => read),
        Stream.filter(done),
        Stream.runHead,
        Effect.flatMap(Effect.fromOption),
        Effect.timeoutOrElse({ duration: SETTLED, orElse: () => Effect.fail(new Cause.UnknownError(undefined, `no list change brings the awaited list after ${Duration.format(SETTLED)}`)) }),
    );

const connectedOver = <const Protocol extends McpProtocol.ProtocolAdapter>(protocol: Protocol) =>
    Effect.fnUntraced(function* <E, R>(beside: Layer.Layer<never, E, R>, settings: Partial<Settings> = {}) {
        const [probe, scheme, served] = yield* Effect.all([Probe.make, Server.scheme(MANIFEST.name), Deferred.make<Server['Service']>()]);
        const combined = Layer.mergeAll(app(probe), beside, Layer.effectDiscard(Server.use((server) => Deferred.succeed(served, server))));
        const client = yield* McpTest.makeClient(
            Server.make({ ...SETTINGS, ...settings, implementation: { ...MANIFEST, name: scheme } }).pipe(
                Effect.flatMap((server) => server.install(combined)),
                Layer.effectDiscard,
                Layer.provide(HandleStore.layer),
                Layer.provide([layerAead, layerSecureRandom, layer, Path.layer]),
                Layer.orDie,
            ),
            { protocols: [protocol] },
        );
        return { probe, client, server: yield* Deferred.await(served) };
    });
const connected = connectedOver(McpProtocol.v2025_11_25);

const Fixtures = {
    Called,
    PNG,
    connected,
    connectedOver,
    hosted,
    INSTRUCTIONS,
    issued: (line: string | undefined) => Schema.decodeUnknownOption(Issued)(line).pipe(Option.map(Struct.get('handle'))),
    lines: ({ content }: { readonly content: readonly unknown[] }) => Array.flatMap(content, (block) => Option.match(readLine(block), { onNone: Array.empty, onSome: ({ text }) => text.split('\n') })),
    names,
    opened: Effect.fnUntraced(function* (protocol: McpProtocol.ProtocolAdapter, { handshake: connect = true }: { readonly handshake?: boolean } = {}) {
        const hosting = yield* hosted('192.0.2.10:7000');
        const { handler, dispose } = HttpRouter.toWebHandler(hosting.layer, { disableLogger: true });
        yield* Effect.addFinalizer(() => Effect.promise(dispose));
        const stateless = Predicate.isTagged(protocol.runtime, 'Stateless');
        const post = (body: unknown, { method = 'POST', headers = {} }: { readonly method?: string; readonly headers?: Record.ReadonlyRecord<string, string> } = {}) =>
            Effect.orDie(Schema.encodeUnknownEffect(Json)(body)).pipe(Effect.flatMap((text) => Effect.promise(() => handler(new Request(ENDPOINT, { method, headers: { accept: 'application/json, text/event-stream', 'content-type': 'application/json', ...headers }, body: text })))));
        const send = (held: Record.ReadonlyRecord<string, string>, { method, ...rest }: Message) => {
            const params = rest.params ?? {};
            return stateless && method !== undefined
                ? post(
                      { ...rest, method, params: { ...params, _meta: { ...Option.getOrUndefined(Schema.decodeUnknownOption(Meta)(params))?._meta, 'io.modelcontextprotocol/protocolVersion': protocol.protocolVersion, 'io.modelcontextprotocol/clientCapabilities': {}, 'io.modelcontextprotocol/clientInfo': CLIENT } } },
                      {
                          headers: {
                              'MCP-Protocol-Version': protocol.protocolVersion,
                              'Mcp-Method': method,
                              ...Record.get(ROUTED, method).pipe(
                                  Option.flatMap((key) => Record.get(params, key)),
                                  Option.filter(Predicate.isString),
                                  Option.map((target) => ({ 'Mcp-Name': target })),
                                  Option.getOrUndefined,
                              ),
                          },
                      },
                  )
                : post({ ...rest, ...(method !== undefined && { method }) }, { headers: held });
        };
        const initialize = post({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: protocol.protocolVersion, capabilities: {}, clientInfo: CLIENT } });
        const handshake = Effect.gen(function* () {
            const answered = yield* initialize;
            const held: Record.ReadonlyRecord<string, string> = { [SESSION]: yield* Effect.fromNullishOr(answered.headers.get(SESSION)), 'Mcp-Protocol-Version': protocol.protocolVersion };
            yield* post({ jsonrpc: '2.0', method: 'notifications/initialized' }, { headers: held });
            return held;
        });
        const held = yield* stateless || !connect ? Effect.succeed<Record.ReadonlyRecord<string, string>>({}) : handshake;
        const call = (method: string, params: Record.ReadonlyRecord<string, unknown> = {}, id: string | number = 'request') => Effect.flatMap(send(held, { jsonrpc: '2.0', id, method, params }), messages);
        const answer = (method: string, params?: Record.ReadonlyRecord<string, unknown>, id?: string | number) => Effect.flatMap(call(method, params, id), (all) => Effect.fromNullishOr(all.at(-1)));
        const tool = (name: string, given: Record.ReadonlyRecord<string, unknown> = {}, extra: Record.ReadonlyRecord<string, unknown> = {}) => answer('tools/call', { name, arguments: given, ...extra });
        return {
            probe: hosting.probe,
            post,
            request: (path: string, init?: RequestInit) => Effect.promise(() => handler(new Request(new URL(path, ENDPOINT), init))),
            messages,
            initialize,
            send: (message: Message) => send(held, message),
            call,
            answer,
            tool,
            called: (name: string, given?: Record.ReadonlyRecord<string, unknown>) => tool(name, given).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Called)), Effect.map(Struct.get('result'))),
        };
    }),
    proxied: Effect.fnUntraced(function* (protocol: McpProtocol.ProtocolAdapter, { presence = PROXY_DEFAULTS.presence, filters = PROXY_DEFAULTS.filters, prefix = PROXY_DEFAULTS.prefix, onCall }: ProxyOptions = {}) {
        const token = MutableRef.make('first');
        const rejected = MutableRef.make(0);
        const stale = MutableRef.make(false);
        const available = MutableRef.make(true);
        const invalidCalls = MutableRef.make(0);
        const hostState = { token, rejected, available };
        const handler = MutableRef.make((yield* upstream(protocol, hostState)).handler);
        const proxy = Layer.effectDiscard(
            Upstream.serve(
                [
                    Upstream.fromHttp({
                        peer: 'Upstream',
                        key: PEER_LABEL,
                        label: PEER_LABEL,
                        endpoint: Effect.sync(() => ({ url: UPSTREAM, headers: { authorization: `Bearer ${MutableRef.get(token)}` } })),
                        refresh: Duration.infinity,
                        filters,
                        presence,
                        prefix,
                        ...Record.getSomes({ onCall: Option.fromUndefinedOr(onCall) }),
                    }),
                ],
                { route: (peers) => Effect.succeed(Array.headNonEmpty(peers)) },
            ),
        ).pipe(
            Layer.provide([
                FetchHttpClient.layer,
                Layer.succeed(FetchHttpClient.Fetch, async (input, init) => {
                    const request = new Request(input, init);
                    const invalid = !MutableRef.get(available) && request.method === 'POST' ? Schema.decodeUnknownOption(StaleCall)(await request.clone().json()) : Option.none();
                    const response = await Option.match(invalid, {
                        onNone: () => MutableRef.get(handler)(request),
                        onSome: ({ id }) => {
                            MutableRef.increment(invalidCalls);
                            return Promise.resolve(Response.json({ jsonrpc: '2.0', id, error: { code: -32_602, message: 'entry no longer available' } }));
                        },
                    });
                    MutableRef.update(stale, (seen) => seen || response.status === 404);
                    return response;
                }),
                layerSecureRandom,
            ]),
        );
        const { client } = yield* connected(proxy);
        yield* relisted(
            client,
            Effect.all([names(client), client.listResources(), client.listResourceTemplates(), client.listPrompts()]),
            ([tools, { resources }, { resourceTemplates }, { prompts }]) => tools.includes(`${prefix}echo`) && resources.some(({ uri }) => uri === 'upstream://note') && resourceTemplates.some(({ name }) => name === 'item') && prompts.some(({ name }) => name === `${prefix}greet`),
        );
        return { client, token, rejected, stale, available, invalidCalls, restart: Effect.map(upstream(protocol, hostState), ({ handler: next }) => MutableRef.set(handler, next)) };
    }),
    relisted,
    SETTLED,
    STATE,
    TEXT,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixtures };
