---
name: effect
description: "Use when calling an Effect domain module family, covering SQL, persistence, clusters, workflows, event logs, AI, MCP, chat platforms, child processes, workers, CLIs, files, encodings, protobuf, crypto, JOSE, and observability"
---

# [TYPESCRIPT_EFFECT]

Covers domain module families `effect` exports by path (`effect/<family>`) and `@effect/*` packages adding drivers, providers, adapters, and bridges.

Use `typescript:coding` for core Effect primitives, `typescript:node` for Node runtime layers, `typescript:transport` for HTTP, RPC, GraphQL, sockets, and `effect/net`, `typescript:ui` for UI and reactivity, and `typescript:testing` for contract test clients.

[REFERENCES]:
- [01]-[SQL](references/sql.md): Statements, schema queries, repositories, migrations, batching, transactions, and drivers
- [02]-[PERSISTENCE](references/persistence.md): Key-value stores, persisted caches, queues, rate limiters, and circuit breakers
- [03]-[DURABLE](references/durable.md): Sharded cluster entities, durable workflows, and encrypted event logs
- [04]-[AI](references/ai.md): Tools, language, embedding, transcription, and decision models, AG-UI, and Agent Skills
- [05]-[MCP](references/mcp.md): MCP servers, middleware, dynamic tool sources, protocol adapters, and clients
- [06]-[CHAT](references/chat.md): Platform-neutral chat routing, handlers, interactions, capabilities, errors, and platform adapters
- [07]-[PROCESSES](references/processes.md): Child processes, worker pools, transferables, shared memory, and command-line programs
- [08]-[FILES_ENCODING](references/files-encoding.md): File systems, path filters, text and archive codecs, binary schemas, and protobuf
- [09]-[SECURITY](references/security.md): WebCrypto primitives, post-quantum signatures, password storage, and JOSE tokens
- [10]-[OBSERVABILITY](references/observability.md): Native OTLP export, Prometheus metrics, OpenTelemetry SDK bridges, and runtime DevTools

## [01]-[FAMILIES]

Families serve one domain role each, and a role a row excludes takes the family it names:

| [INDEX] | [FAMILY]                       | [FITS]                                          | [NOT]                                         |
| :-----: | :----------------------------- | :---------------------------------------------- | :-------------------------------------------- |
|  [01]   | `effect/sql`                   | Relational queries, models, migrations, batches | Key lookups (`KeyValueStore`)                 |
|  [02]   | `effect/persistence`           | Cross-call stores, caches, queues, rate limits  | Process-local caches (`Cache`)                |
|  [03]   | `effect/workflow`, `/cluster`  | Crash-recoverable steps and sharded actors      | Single queued jobs (`PersistedQueue`)         |
|  [04]   | `effect/eventlog`              | Local-first state synced across devices         | Server-owned rows (`effect/sql`)              |
|  [05]   | `effect/ai`                    | Models, tools, MCP, AG-UI, Agent Skills         | Chat platform bots (`effect/chat`)            |
|  [06]   | `effect/chat`                  | Multi-platform chat bots and interactions       | Model sessions (`effect/ai/Chat`)             |
|  [07]   | `effect/process`, `/workers`   | Child processes, worker threads, shared memory  | Work running on one thread's fibers           |
|  [08]   | `effect/cli`                   | Programs parsing flags, arguments, and prompts  | Flagless servers (`Layer.launch`)             |
|  [09]   | `effect/encoding`              | Text, stream, archive, and binary schema codecs | Domain records (`Schema`)                     |
|  [10]   | `effect/protobuf`              | Wire-level Protocol Buffers from descriptors    | Schema-derived binary (`SchemaBinary`)        |
|  [11]   | `effect/crypto`, `effect/jose` | Digests, keys, ciphers, signatures, JOSE tokens | Structural hashing (`Hash.hash`)              |
|  [12]   | `effect/observability`         | Native OTLP export, OTLP proxy, Prometheus      | Spans and logs in libraries (`Effect.fn`)     |
|  [13]   | `effect/devtools`              | Live span, metric, and fiber inspection streams | Telemetry collectors (`effect/observability`) |

## [02]-[HOSTS]

Custom engines lacking a standard platform layer build host services over their own primitives, letting `FileSystem`, `ChildProcessSpawner`, and `Path` consumers run unchanged:
- `FileSystem.make(FileSystem.makeNoop(primitives))` derives `exists`, `glob`, `readFileString`, `stream`, `sink`, and `writeFileString`
- `ChildProcessSpawner.make(spawn)` derives `exitCode`, `exitStatus`, `string`, `lines`, and stream helpers from one `spawn` returning `makeHandle`
- `Path.make({ ...base, resolve })` derives `resolveWithin` from `parse`, `resolve`, `relative`, `isAbsolute`, and `sep`
- Engine rejections map to `PlatformError.systemError({ _tag, module, method, pathOrDescriptor, cause })`, reading `_tag` from errno codes
- Unsupported options fail with `PlatformError.badArgument` naming the method in place of falling through to `NotFound`
- `Layer.succeed(Scheduler.Scheduler, new Scheduler.MixedScheduler('sync'))` yields fibers via microtasks; subclass `shouldYield` to cap sync work

## [03]-[CONTRACTS]

Contracts (`Toolkit`, `Entity`, `Workflow`, `EventGroup`) declare schemas once, letting handlers, clients, and proxies derive from them:
- Contract fields reference owning record schemas (`parameters: { id: Document.fields.id }`), never restated `Schema.String` definitions
- Handlers bind through one layer built from services read once at layer construction

## [04]-[ERRORS]

Family errors wrap a tagged `reason` union in one class: `SqlError`, `MigrationError`, `AiError`, `McpClientError`, `PlatformError`, `WorkerError`, `CryptoError`, `JoseError`, `ChatError`, `ChatMarkdownError`, `RateLimiterError`, `CircuitBreakerError`, `PersistedQueueError`, `ClusterError`, and `EncodingError`:
- `Effect.catchReason(errorTag, reasonTag, handler, orElse)` handles one reason while `orElse` receives remaining reasons
- `Effect.catchReason('JoseError', 'KeySetUnavailable', Effect.fail, () => Effect.succeedNone)` keeps one reason failing and recovers others
- `Effect.catchReasons(errorTag, { Reason: handler }, orElse)` dispatches per reason tag; `Effect.unwrapReason(errorTag)` lifts reasons directly
- Causes holding defects bypass reason handlers and promote typed failures to defects
- `PlatformError` reasons divide into `BadArgument` and `SystemError` tagged by `SystemErrorTag` (`NotFound`, `PermissionDenied`, `AlreadyExists`)
- `Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))` treats absent directories as empty
