# [MCP]

## [01]-[SERVERS]

`McpServer` serves tools, resources, prompts, and skills over stdio or HTTP, each registered by a layer:
- `McpServer.toolkit`, `resource`, `prompt`, and `skill` are layers, and their `register*` forms are effects that capture the caller's services
- `McpServer.toolSource({ list, call })` reads a catalog on each request, beside static toolkits
- `McpServer.toolkit(kit, { content })` returns custom content blocks in place of `structuredContent` and its `outputSchema`
- `McpServer.resource` templates take one `McpSchema.param(name, schema)` per hole, and no `{?query}` part
- `McpServer.prompt({ name, parameters, content })` marks a parameter required unless its field is `McpSchema.optional(S)`
- Services a handler needs become `McpServer.McpRequest<'Requires', S>`, met by middleware or the transport (`HttpRouter.Request` on HTTP)

Middleware wraps every request but `initialize`, and on a list it runs around `visibility` checks and each `toolSource` `list`:

```ts
import { ATTR_GEN_AI_TOOL_NAME, ATTR_MCP_METHOD_NAME, ATTR_MCP_RESOURCE_URI } from '@opentelemetry/semantic-conventions/incubating';
import { UndefinedOr } from 'effect';
import { McpServer } from 'effect/ai';

const targets: { readonly [K in McpServer.MiddlewareMethod]?: string } = {
    'tools/call': ATTR_GEN_AI_TOOL_NAME,
    'resources/read': ATTR_MCP_RESOURCE_URI,
};
const metrics = McpServer.middleware((effect, { method, target }) =>
    measured(effect, {
        [ATTR_MCP_METHOD_NAME]: method,
        ...UndefinedOr.match(targets[method], { onUndefined: () => ({}), onDefined: (name) => ({ [name]: target }) }),
    }),
);
```

`measured` records a duration histogram under its attributes, and options also hold `payload`, `requestContext`, `headers`, and `sessionId`:

| [INDEX] | [FORM]                              | [WRAPS]                                                  |
| :-----: | :---------------------------------- | :------------------------------------------------------- |
|  [01]   | `m.layer`                           | Registrations receiving the layer                        |
|  [02]   | `m.layerGlobal`, `{ global: true }` | Every registration outside local middleware, once        |
|  [03]   | `a.combine(b).layer`                | Reached registrations, executing `b` outside `a`         |
|  [04]   | `McpServer.visibility(check)`       | Registrations gated per request on lists and calls       |
|  [05]   | `McpSchema.EnabledWhen` annotation  | Registrations filtered by client protocol and capability |

Decorating `McpServer.McpServer` rewrites every registration under it, as by dropping output schemas:

```ts
import { Layer } from 'effect';
import { McpSchema, McpServer } from 'effect/ai';

const Compact = Layer.effect(
    McpServer.McpServer,
    McpServer.McpServer.useSync((server) =>
        McpServer.McpServer.of({
            ...server,
            addTool: ({ tool, ...options }) => server.addTool({ ...options, tool: new McpSchema.Tool({ ...tool, outputSchema: undefined }) }),
        }),
    ),
);
```

Failures reach the client by origin and protocol revision:

| [INDEX] | [FAILURE]                              | [CLIENT_SEES]                                                     |
| :-----: | :------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Declared `failure`, `'error'` mode     | `isError` text of `Error.message` or JSON encoding                |
|  [02]   | Declared `failure`, `'return'` mode    | `isError` text of JSON encoding                                   |
|  [03]   | Parameter decode, `v2025_11_25` onward | `isError` text `Invalid parameters for tool '<name>'`             |
|  [04]   | Parameter decode, older protocols      | JSON-RPC `InvalidParams`                                          |
|  [05]   | Undeclared failure or defect           | Generic `isError` text; cause logged and sent to `ErrorReporter`  |
|  [06]   | `InternalError` from `addTool` handler | `isError` text from `v2025_11_25`, JSON-RPC `InternalError` prior |
|  [07]   | Middleware `McpSchema.McpErrorBase`    | JSON-RPC error preserving code, message, and data                 |
|  [08]   | Middleware defect or other failure     | JSON-RPC `InternalError`; cause logged and reported               |
|  [09]   | Registration hidden by visibility      | Method-specific not-found error                                   |
|  [10]   | Resource or prompt handler failure     | JSON-RPC `InternalError` with error message                       |
|  [11]   | Template or prompt parameter decode    | JSON-RPC `InvalidParams`                                          |

Results, notifications, and input:
- Successes return `structuredContent` beside one JSON text block, and `Schema.Void` empty content
- `v2025_06_18` and `v2025_11_25` drop `structuredContent` and `outputSchema` that are no object
- `_meta[McpSchema.TOOL_ERROR_META_KEY]` marks a structured tool error
- Registrations send one `list_changed` per kind, and a visibility change sends none, so a server that gates by state notifies itself
- `layerHttpRequestScoped` and `allowSubscriptions: false` advertise `listChanged: false`
- Stateful protocols ask by `McpServer.elicit`, failing with `ElicitationDeclined` on a refusal and interrupting on a cancel
- `v2026_07_28` is stateless: a handler returns `McpSchema.InputRequired` and reads `inputResponses` from `McpRequestContext` on resume
- `requestState` of a paused call is sealed as an encrypted token for the tool's audience
- `McpSchema.ProgressToken` decodes `requestMetadata.progressToken` for `server.notifications['notifications/progress']`

Transport and telemetry:
- Requests trace as `tools/call <tool>` or `prompts/get <prompt>` under `params._meta.traceparent`, with arguments by `Toolkit.RecordToolArguments`
- `McpServer.layerStdio` owns stdout, and logs go to stderr
- `layerHttp` checks `Origin` against `allowedOrigins`, and a loopback server checks `Host` in `HttpRouter.middleware`
- `cacheHints` sets list freshness on `v2026_07_28` (`{ ttl, cacheScope: 'private' }`)
- `Object.values(McpProtocol)` lists every revision a server can serve, `adapter.runtime._tag` marking the stateless one

## [02]-[CLIENTS]

`McpClient.make` speaks one protocol over the `McpClient.Transport` in context, so a client tries each, newest first:

```ts
import { Effect } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';

const connect = (url: string) =>
    Effect.flip(
        Effect.forEach([McpProtocol.v2026_07_28, McpProtocol.v2025_11_25], (protocol) =>
            Effect.flip(
                McpClient.make({ name: 'client', version: '1.0.0' }).pipe(
                    Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url, protocol })),
                ),
            ),
        ),
    );
```

`Effect.flip` stops the loop at the first connection, and a full refusal fails with one error per protocol:
- `McpClient.ProtocolVersion` starts at `2025-03-26`
- `McpClient.http` reads `HttpClient` and `McpClient.stdio` spawns by `ChildProcessSpawner`, their `layer` forms fixing one protocol
- `timeout` on `make` bounds connection and discovery, `discoveryLimits` caps pages and items, and each later call takes its own `timeout`
- `callTool({ tool, arguments })` returns a result with `isError`, and with `schema` fails with `ToolError` and decodes `structuredContent`
- `listToolsWithCacheHint` returns freshness hints, and `listSkills` needs `extensions: { skills: true }`
- `McpClient.toolkit(client, options)` builds a `LanguageModel` toolkit, rebuilt as the remote tools change
- Clients drop server notifications and resource templates, so a proxy polls on a schedule through `transport.request`
- `McpClientError` reasons that mean an expired session: `ClosedError` with `sessionExpired`, and `HttpError` with status 401 or 403
