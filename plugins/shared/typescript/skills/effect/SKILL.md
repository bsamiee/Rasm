---
name: effect
description: "Use when calling an Effect domain module family, covering SQL, persistence, clusters, workflows, event logs, AI, MCP, chat platforms, child processes, workers, CLIs, files, encodings, protobuf, crypto, JOSE, and observability"
---

# [TYPESCRIPT_EFFECT]

Domain module families of `effect` import by path (`effect/<family>`), and `@effect/*` packages add drivers, providers, and bridges.

Use `typescript:typescript-coding` for core Effect, `typescript:node` for Node layers, `typescript:transport` for networking, `typescript:typescript-ui` for interfaces, and `typescript:typescript-testing` for test clients.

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

Each family serves one role, and its neighbor column names the module for a close one:

| [INDEX] | [FAMILY]                       | [ROLE]                                          | [NEIGHBOR]                                   |
| :-----: | :----------------------------- | :---------------------------------------------- | :------------------------------------------- |
|  [01]   | `effect/sql`                   | Relational queries, models, migrations, batches | Key lookups: `KeyValueStore`                 |
|  [02]   | `effect/persistence`           | Stores, caches, queues, limits across calls     | One process: `Cache`                         |
|  [03]   | `effect/workflow`, `/cluster`  | Crash-recoverable steps and sharded actors      | One queued job: `PersistedQueue`             |
|  [04]   | `effect/eventlog`              | Local-first state synced across devices         | Rows a server owns: `effect/sql`             |
|  [05]   | `effect/ai`                    | Models, tools, MCP, AG-UI, Agent Skills         | Bots on chat platforms: `effect/chat`        |
|  [06]   | `effect/chat`                  | Chat bots and interactions across platforms     | Model sessions: `effect/ai/Chat`             |
|  [07]   | `effect/process`, `/workers`   | Child processes, worker threads, shared memory  | Concurrency on one thread: fibers            |
|  [08]   | `effect/cli`                   | Programs with flags, arguments, and prompts     | Servers without flags: `Layer.launch`        |
|  [09]   | `effect/encoding`              | Text, stream, archive, and binary schema codecs | Domain records: `Schema`                     |
|  [10]   | `effect/protobuf`              | Protocol Buffers from descriptors               | Binary form of a schema: `SchemaBinary`      |
|  [11]   | `effect/crypto`, `effect/jose` | Digests, keys, ciphers, signatures, JOSE tokens | Structural hashing: `Hash.hash`              |
|  [12]   | `effect/observability`         | OTLP export, OTLP proxy, Prometheus             | Spans and logs of a library: `Effect.fn`     |
|  [13]   | `effect/devtools`              | Live spans, metrics, and fibers                 | Telemetry collectors: `effect/observability` |

## [02]-[HOSTS]

Engines without a platform package implement the host services from their own primitives, and every consumer runs unchanged:
- `FileSystem.make(FileSystem.makeNoop(primitives))` derives `exists`, `glob`, `readFileString`, `stream`, `sink`, and `writeFileString`
- `ChildProcessSpawner.make(spawn)` derives `exitCode`, `exitStatus`, `string`, `lines`, and stream readers from a `spawn` returning `makeHandle`
- `Path.make({ ...base, resolve })` derives `resolveWithin`
- Engine rejections map to `PlatformError.systemError({ _tag, module, method, pathOrDescriptor, cause })`, with `_tag` read from errno codes
- Options an engine lacks fail as `PlatformError.badArgument` naming the method
- `new Scheduler.MixedScheduler('sync')` under `Scheduler.Scheduler` resumes fibers by microtask, and `shouldYield` caps synchronous work

## [03]-[CONTRACTS]

`Toolkit`, `Entity`, `Workflow`, and `EventGroup` state schemas once, and handlers, clients, and proxies derive from them:
- Fields reference the record that owns them (`payload: { id: Document.fields.id }`)
- Handlers bind in one layer that reads its services as it builds

## [04]-[ERRORS]

Family errors hold a tagged `reason`, recovered by `Effect.catchReasons`:
- Reason errors: `SqlError`, `AiError`, `McpClientError`, `PlatformError`, `WorkerError`, `CryptoError`, `JoseError`, `ChatError`
- Limit errors with a reason: `RateLimiterError`, `CircuitBreakerError`
- `MigrationError` and `EncodingError` discriminate by `kind`, `ChatMarkdownError` by its tagged `cause`, and `ClusterError` members by `_tag`
- `PlatformError` reasons are `BadArgument` or a `SystemErrorTag` (`NotFound`, `PermissionDenied`, `AlreadyExists`)
- `Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))` reads an absent folder as empty
