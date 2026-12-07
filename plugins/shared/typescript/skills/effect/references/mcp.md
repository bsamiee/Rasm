# [MCP]

## [01]-[SERVERS]

`McpServer` registers tools, dynamic tool sources, resources, templates, prompts, and skills served over stdio or HTTP. Registrations read `McpServer` from context, with `registerToolkit` calling `addTool` per tool:
- `McpServer.toolkit`, `toolSource`, `resource`, `prompt`, and `skill` are layers; `register*` variants are effects capturing caller services
- `McpServer.toolSource({ list, call })` and `registerToolSource` evaluate dynamic tool catalogs per request alongside static toolkits
- `McpServer.skill(skill, { uri })` serves an `effect/ai/Skill` bundle
- `McpServer.toolkit(kit, { content })` emits custom content blocks while omitting `outputSchema` and `structuredContent`
- `McpServer.resource` URI templates accept one schema per `${}` hole named via `McpSchema.param(name, schema)` without `{?query}` expansion
- `McpServer.prompt({ name, parameters, content })` derives requirements from field optionality; `McpSchema.optional(S)` omits `undefined` keys
- Handler services become `McpServer.McpRequest<'Requires', S>` markers discharged by MCP middleware or transports (`HttpRouter.Request` on HTTP)
- `addTool` and siblings merge optional `services` under request context, letting request services win

Middleware wraps `MiddlewareMethod` operations (`tools/call`, `resources/read`, `prompts/get`, `completion/complete`, `skills/get`, `tools/list`, `resources/list`, `resources/templates/list`, `prompts/list`, `skills/list`, `resources/directory/read`) and never `initialize`. On list requests it runs around `visibility` checks and `toolSource` `list` calls (`target: ''`, `payload: undefined` on `toolSource.list`, then per returned tool). It reads `{ method, target, payload, requestContext, headers, sessionId }` and sees an opaque `MiddlewareSuccess`:

```ts
const operations: { readonly [K in McpServer.MiddlewareMethod]?: (target: string) => Record.ReadonlyRecord<string, string> } = {
    'tools/call': (target) => ({ [ATTR_GEN_AI_TOOL_NAME]: target }),
    'resources/read': (target) => ({ [ATTR_MCP_RESOURCE_URI]: target }),
};
const metrics = McpServer.middleware((effect, { method, target }) =>
    UndefinedOr.match(operations[method], {
        onUndefined: () => effect,
        onDefined: Effect.fnUntraced(function* (attributing) {
            const [duration, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
            yield* Metric.update(Metric.withAttributes(operationDuration, { [ATTR_MCP_METHOD_NAME]: method, ...attributing(target) }), duration);
            return yield* exit;
        }),
    }),
);
```

`operationDuration` is an `mcp.server.operation.duration` histogram over `Duration.toSeconds`; `metrics.layerGlobal` installs it server-wide, leaving unlisted methods untouched:

| [INDEX] | [FORM]                              | [WRAPS]                                                  |
| :-----: | :---------------------------------- | :------------------------------------------------------- |
|  [01]   | `m.layer`                           | Registrations receiving the layer                        |
|  [02]   | `m.layerGlobal`, `{ global: true }` | Every registration outside local middleware, once        |
|  [03]   | `a.combine(b).layer`                | Reached registrations, executing `b` outside `a`         |
|  [04]   | `McpServer.visibility(check)`       | Registrations gated per request on lists and calls       |
|  [05]   | `McpSchema.EnabledWhen` annotation  | Registrations filtered by client protocol and capability |

Server-wide registration rewrites decorate `McpServer.McpServer` via `Layer.effectContext` (stripping `outputSchema` or capturing registrations without a transport):

```ts
const [server, registered] = yield* Effect.all([McpServer.McpServer.make, Ref.make<Record.ReadonlyRecord<string, Parameters<McpServer.McpServer['Service']['addTool']>[0]>>({})]);
yield* McpServer.registerToolkit(toolkit).pipe(Effect.provideService(McpServer.McpServer, McpServer.McpServer.of({ ...server, addTool: (options) => Ref.update(registered, Record.set(options.tool.name, options)) })));
```

Failures map to wire responses by origin and protocol revision:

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

Tool result and stateless protocol rules:
- Tool successes emit `structuredContent` beside one JSON text block (`Schema.Void` emits empty content)
- `_meta[McpSchema.TOOL_ERROR_META_KEY]` marks structured tool errors
- Protocols `v2025_06_18` and `v2025_11_25` drop non-object `structuredContent` and `outputSchema`
- `addTool`, `addResource`, `addResourceTemplate`, and `addPrompt` coalesce `list_changed` notifications per kind
- Visibility changes emit no notification unless the server snapshots visible sets and notifies on XOR changes
- `layerHttpRequestScoped` and `allowSubscriptions: false` advertise `listChanged: false`
- Stateful protocols support `McpServer.elicit` via `McpServerClient`, failing `ElicitationDeclined` on decline and interrupting on cancel
- Stateless `v2026_07_28` pauses for input via `McpSchema.InputRequired`, returned by raw handlers or failed from `Toolkit` tools
- Seal `requestState` via `Jwt.encrypt` scoped to the tool audience; read `inputResponses` and `requestState` from `McpRequestContext` on resume
- `McpSchema.ProgressToken` decodes `requestMetadata.progressToken` for `server.notifications['notifications/progress']`
- Requests trace under `tools/call <tool>`, `prompts/get <prompt>`, or method spans, parenting from `params._meta.traceparent`
- `Toolkit.RecordToolArguments` adds `gen_ai.tool.call.arguments` to request spans; `McpServer.layerStdio` reserves stdout and logs to stderr
- `layerHttp` checks `Origin` against `allowedOrigins`; loopback servers guard `Host` via `HttpRouter.middleware` and `NetAddress.loopbackAddresses`
- `cacheHints` sets `v2026_07_28` list freshness (`{ ttl, cacheScope: 'private' }`), defaulting omitted kinds to `ttlMs: 0`
- `Object.values(McpProtocol)` sorted newest first serves every revision (`v2024_11_05` through `v2026_07_28`); `adapter.runtime._tag` marks mode

## [02]-[CLIENTS]

`McpClient.make(options)` connects through `McpClient.Transport` in context; negotiating protocol adapters newest first preserves refusal diagnostics:

```ts
const connect = Effect.flip(Effect.forEach(protocols, (protocol) => Effect.flip(McpClient.make(info).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url, protocol }))))));
```

`protocols` lists client-supported `McpProtocol` adapters (`v2026_07_28` through `v2025_03_26`) newest first and `info` holds `{ name, version }`:
- `McpClient.ProtocolVersion` covers `'2025-03-26'`, `'2025-06-18'`, `'2025-11-25'`, and `'2026-07-28'` (excluding `2024-11-05`)
- `McpClient.http({ url, protocol, headers })` reads `HttpClient`; `McpClient.stdio({ command, protocol })` spawns via `ChildProcessSpawner`
- `McpClient.layerHttp` and `layerStdio` fix one protocol and provide `McpClient` as a service
- `timeout` on `make` (60 seconds default) bounds `initialize` and discovery scans while `discoveryLimits` caps pages and items
- `callTool`, `getPrompt`, and `readResource` run unbounded unless given per-call `timeout`
- `listToolsWithCacheHint` returns `2026-07-28` cache hints; `listSkills` requires `extensions: { skills: true }` (`onInvalidSkill` skips invalid)
- `callTool({ tool, arguments })` returns `CallToolResult` (`isError` included); passing `schema` fails `ToolError` and decodes `structuredContent`
- `McpClient.toolkit(client, options)` builds a `LanguageModel` toolkit (`Tool.Strict` `false`; rebuild when remote tools change)
- `McpClient` ignores server notifications and resource templates; proxies poll on `Schedule.spaced` via `transport.request`
- `McpClientError.reason` variants: `TransportError`, `ProtocolError`, `HttpError`, `UnsupportedError`, `ClosedError`, `InputRequiredError`
- Remaining `McpClientError.reason` variants: `TimeoutError`, `LimitError`, `ConfigurationError`, `ValidationError`, `ToolError`
- `ClosedError` with `sessionExpired` or `HttpError` 401/403 signals expired sessions requiring reconnection
