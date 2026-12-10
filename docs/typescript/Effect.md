# [EFFECT]

Unstable, experimental, and newest stable names of `effect` and `@effect/*` packages, and rules for choosing between them.

## [01]-[STABILITY]

`@stability` tags state which release can break an API, a major for `stable` and untagged, a minor for `unstable`, and a patch for `experimental`:
- Tags state upgrade cost alone, and a module covering a case comes before a package, a wrapper, or custom code at any tag
- Families include layers, schemas, errors, and test modules that replace hand-written ones
- Export tags decide over module tags, as stable modules hold unstable and experimental exports
- Update `effect` and `@effect/*` packages of its version together, and rerun checks and suites of every importer after a patch release
- Modules import by name from `effect` or a family entry (`import { Zip } from 'effect/encoding'`), and modules absent from an entry by full path
- `@effect/platform-*` modules import by full path, as a package entry loads every driver (`NodeRedis` imports `redis`)
- Use `docs/typescript/Quality.md` for import bans

## [02]-[CORE]

Modules and exports of `effect`, newest stable exports last:

| [INDEX] | [STABILITY]  | [NAMES]                                                                                  | [USE]                         |
| :-----: | :----------- | :--------------------------------------------------------------------------------------- | :---------------------------- |
|  [01]   | Unstable     | `FileSystem`, `Path`, `PathFilter`, `Stdio`, `Terminal`, `PlatformError`                 | Host access and its failures  |
|  [02]   | Unstable     | `ExecutionPlan`, `{Effect,Stream}.withExecutionPlan`                                     | Ordered fallback resources    |
|  [03]   | Unstable     | `ErrorReporter`, `Effect.withErrorReporting`                                             | Failures sent to trackers     |
|  [04]   | Unstable     | `LayerMap`, `LayerRef`                                                                   | Layers by key, rebuilt layers |
|  [05]   | Unstable     | `PartitionedSemaphore`, `HashRing`                                                       | Fair permits, key placement   |
|  [06]   | Unstable     | `TxQueue` operations, `TxChunk`, `TxSubscriptionRef.changes`                             | Transactional state           |
|  [07]   | Unstable     | `TxPubSub.{subscribe,acquireSubscriber,releaseSubscriber}`                               | Transactional subscriptions   |
|  [08]   | Unstable     | `ByteSize`, `Bytes`, `Rational`, `BigInt.{nthRoot,nthRootUnsafe}`                        | Sizes, joined bytes, ratios   |
|  [09]   | Unstable     | `SemVer`, `SemVerRange`, `Version`, `Graph`                                              | Versions, ranges, graphs      |
|  [10]   | Unstable     | `Newtype`, `Arbitrary`, `ChannelSchema`                                                  | Newtypes, samples, channels   |
|  [11]   | Unstable     | `ConfigProvider.{fromDotEnv,fromDir}`, `Config.ByteSize`                                 | `.env` files, mounted secrets |
|  [12]   | Unstable     | `Match.{literals,literalsExhaustive}`                                                    | Handlers keyed by literal     |
|  [13]   | Unstable     | `Metric.{remove,removeUnsafe,registerUnsafe}`, `Pool.stats`, `Logger.toFile`             | Series, pools, log files      |
|  [14]   | Unstable     | `RequestResolver.persisted`, `Stream.limitBytes`                                         | Stored results, byte limits   |
|  [15]   | Unstable     | `String.{isWellFormed,toWellFormed}`, `Schema.isAscii`                                   | Text safe to encode           |
|  [16]   | Unstable     | `JsonSchema.{fromSchemaOpenApi3_0,fromSchemaOpenApi3_1}`, `Schema.toCodecGoJson`         | OpenAPI schemas, Go JSON      |
|  [17]   | Unstable     | `Schema.{ByteSize,Rational,SemVer,SemVerRange,Graph}`                                    | Fields of core values         |
|  [18]   | Unstable     | `Schema.{Headers,Cookie,Cookies,RecordFromCookies,RetryAfter,LinkHeaderFromString}`      | Decoded HTTP headers          |
|  [19]   | Unstable     | `Schema.{UrlParams,RecordFromUrlParams,JsonFromUrlParamsField,DateTimeUtcFromHttpDate}`  | Decoded queries, HTTP dates   |
|  [20]   | Unstable     | `Schema.{IpAddress,IpNetwork,IpInterface,MacAddress,InetAddress,SocketAddress}`          | Decoded addresses             |
|  [21]   | Unstable     | `Schema.{AeadKey,CipherKey,MacKey,KeyWrapKey}`                                           | Secret keys                   |
|  [22]   | Unstable     | `Schema.{Signature,KeyAgreement,KeyWrap}{PublicKey,PrivateKey}`                          | Key pairs                     |
|  [23]   | Unstable     | `SchemaRepresentation.{SemVerReviver,SemVerRangeReviver,RationalReviver,isAsciiReviver}` | Schemas restored from JSON    |
|  [24]   | Unstable     | `SchemaTransformation.{byteSizeFromString,byteSizeFromBigInt,byteSizeFromNumber}`        | Byte sizes in other schemas   |
|  [25]   | Experimental | `Schema.{DomainName,Host,HostPort,Port,DnsRecord,DnsRecordType,ScopedIpv6Literal}`       | Decoded endpoints             |
|  [26]   | Experimental | `Supervisor`, `FiberDiagnostics`, `Effect.withSupervisor`                                | Fibers, waits, lost defects   |
|  [27]   | Experimental | `Glob`, `IgnoreFile`, `TextDiff`, `Codegen`                                              | Globs, diffs, generated code  |
|  [28]   | Stable       | `Match.whenFilter`, `Filter.map`, `String.hasNonWhitespace`                              | Cases by filter, blank text   |
|  [29]   | Stable       | `Semaphore.{withPermitsTraced,takeScoped}`, `Runtime.InterruptExitCode`                  | Traced waits, exit codes      |
|  [30]   | Stable       | `Duration.{fromIso,formatIso,toMicros}`, `Schema.DurationFromIsoString`                  | ISO 8601 durations            |
|  [31]   | Stable       | `Cron.DstOverlapPolicy`                                                                  | Hours clocks repeat           |
|  [32]   | Stable       | `Latch.isLatch`, `Semaphore.isSemaphore`, `TxRef.isTxRef`, `PubSub.isSubscription`       | Type guards                   |
|  [33]   | Stable       | `Context.isServiceNotFoundError`, `PartitionedSemaphore.isPartitionedSemaphore`          | Type guards                   |

Core rules:
- `ExecutionPlan` moves to a different resource after a failure, `Schedule` retries one resource
- `Schema` values decode encoded input through `FromString`, `FromBytes`, or `FromFormat` variants where one exists
- `Schema` holds one schema per IP and MAC address kind (`Ipv4PrivateAddress`) and per DNS record type (`DnsMxRecord`)
- `FiberDiagnostics` around a program's main effect shows what a hung fiber waits on

## [03]-[UNSTABLE_FAMILIES]

Modules of `effect/<family>`:

| [INDEX] | [FAMILY]        | [MODULES]                                                                                     | [USE]                  |
| :-----: | :-------------- | :-------------------------------------------------------------------------------------------- | :--------------------- |
|  [01]   | `ai`            | `LanguageModel`, `EmbeddingModel`, `TranscriptionModel`, `DecisionModel`, `Decision`, `Model` | Models of any provider |
|  [02]   | `ai`            | `Prompt`, `Response`, `Chat`, `Tokenizer`, `IdGenerator`, `ResponseIdTracker`, `AiError`      | Conversations          |
|  [03]   | `ai`            | `Tool`, `Toolkit`, `Skill`, `AnthropicStructuredOutput`, `OpenAiStructuredOutput`             | Typed tools and output |
|  [04]   | `ai`            | `McpServer`, `McpSchema`, `McpProtocol`, `McpTest`, `Telemetry`, `WorkloadIdentity`           | MCP, spans, identities |
|  [05]   | `chat`          | `Chat`, `ChatAdapter`, `ChatHandler`, `ChatEvent`, `ChatMessage`, `ChatThread`, `ChatError`   | Bots on chat platforms |
|  [06]   | `chat`          | `ChatInteraction`, `ChatUi`, `ChatMarkdown`, `ChatTest`                                       | Controls, long replies |
|  [07]   | `cli`           | `Command`, `Argument`, `Flag`, `GlobalFlag`, `Param`, `Primitive`, `Prompt`, `CommandSpec`    | Commands, prompts      |
|  [08]   | `cli`           | `CliConfig`, `CliError`, `CliOutput`, `HelpDoc`, `Completions`, `TerminalCapabilities`        | Help, color detection  |
|  [09]   | `cluster`       | `Entity`, `EntityAddress`, `EntityId`, `EntityType`, `EntityProxy`, `EntityProxyServer`       | State addressed by id  |
|  [10]   | `cluster`       | `EntityResource`, `Singleton`, `SingletonAddress`, `ClusterCron`, `ClusterWorkflowEngine`     | Cluster-wide jobs      |
|  [11]   | `cluster`       | `Sharding`, `ShardingConfig`, `ShardingRegistrationEvent`, `ShardId`, `ClusterSchema`         | Shard routing          |
|  [12]   | `cluster`       | `Runner`, `RunnerAddress`, `RunnerHealth`, `RunnerServer`, `RunnerStorage`, `Runners`         | Cluster membership     |
|  [13]   | `cluster`       | `HttpRunner`, `SocketRunner`, `SingleRunner`, `TestRunner`, `SqlRunnerStorage`, `MachineId`   | Runner transports      |
|  [14]   | `cluster`       | `Message`, `MessageStorage`, `MessageRetention`, `SqlMessageStorage`, `Envelope`, `Reply`     | Persisted mailboxes    |
|  [15]   | `cluster`       | `DeliverAt`, `Snowflake`, `ClusterError`, `ClusterMetrics`, `K8sHttpClient`, `K8sTypes`       | Ids, Kubernetes        |
|  [16]   | `crypto`        | `Aead`, `Cipher`, `Digest`, `Kdf`, `Mac`, `Password`, `SecureRandom`, `Signature`             | Ciphers, hashes, ids   |
|  [17]   | `crypto`        | `KeyAgreement`, `KeyFormat`, `KeyWrap`, `WebCrypto`, `CryptoError`                            | Key exchange, formats  |
|  [18]   | `devtools`      | `DevTools`, `DevToolsClient`, `DevToolsSchema`, `DevToolsServer`                              | Live spans, metrics    |
|  [19]   | `encoding`      | `Csv`, `JsonArray`, `Ndjson`, `SchemaBinary`, `Sse`, `Tar`                                    | Streams, binary, tar   |
|  [20]   | `encoding`      | `Ini`, `Json5`, `Jsonc`, `Toml`, `Yaml`                                                       | Configuration files    |
|  [21]   | `eventlog`      | `Event`, `EventGroup`, `EventLog`, `EventJournal`, `EventRow`, `SqlEventJournal`              | Offline writes         |
|  [22]   | `eventlog`      | `EventLogRemote`, `EventLogMessage`, `EventLogEncryption`, `EventLogSessionAuth`              | Sync with a server     |
|  [23]   | `eventlog`      | `EventLogServer`, `EventLogServerEncrypted`, `EventLogServerUnencrypted`                      | Sync servers           |
|  [24]   | `eventlog`      | `SqlEventLogServerEncrypted`, `SqlEventLogServerUnencrypted`                                  | Sync server storage    |
|  [25]   | `http`          | `HttpClient`, `HttpClientRequest`, `HttpClientResponse`, `HttpClientError`, `FetchHttpClient` | Outgoing requests      |
|  [26]   | `http`          | `HttpRouter`, `HttpServer`, `HttpServerRequest`, `HttpServerResponse`, `HttpServerError`      | Servers                |
|  [27]   | `http`          | `HttpEffect`, `HttpMiddleware`, `HttpPlatform`, `HttpServerRespondable`, `HttpStaticServer`   | Handlers, files        |
|  [28]   | `http`          | `HttpBody`, `HttpIncomingMessage`, `Multipart`, `MultipartParser`, `Template`                 | Bodies, uploads        |
|  [29]   | `http`          | `Cookies`, `Etag`, `Headers`, `HttpMethod`, `HttpStatus`, `HttpTraceContext`, `Mime`          | Message metadata       |
|  [30]   | `http`          | `FindMyWay`, `Url`, `UrlParams`, `ProblemDetails`                                             | Routes, RFC 9457       |
|  [31]   | `http-api`      | `HttpApi`, `HttpApiGroup`, `HttpApiEndpoint`, `HttpApiSchema`, `HttpApiError`                 | HTTP contracts         |
|  [32]   | `http-api`      | `HttpApiBuilder`, `HttpApiMiddleware`, `HttpApiSecurity`, `HttpApiTest`, `OpenApi`            | Servers, OpenAPI       |
|  [33]   | `http-api`      | `HttpApiClient`, `HttpApiClientError`, `HttpApiScalar`, `HttpApiSwagger`                      | Clients, API pages     |
|  [34]   | `jose`          | `Jwt`, `Jws`, `Jwe`, `Jwk`, `Jwks`, `JoseError`                                               | Signed, encrypted JWTs |
|  [35]   | `net`           | `NetAddress`, `IpNetwork`, `IpInterface`                                                      | IP, MAC, CIDR values   |
|  [36]   | `observability` | `Otlp`, `OtlpTracer`, `OtlpMetrics`, `OtlpLogger`, `OtlpExporter`, `OtlpResource`             | OTLP without an SDK    |
|  [37]   | `observability` | `OtlpSerialization`, `OtlpProxy`, `PrometheusMetrics`                                         | Prometheus, OTLP proxy |
|  [38]   | `persistence`   | `KeyValueStore`, `Persistable`, `Persistence`, `PersistedCache`, `PersistedQueue`             | Stored results, jobs   |
|  [39]   | `persistence`   | `RateLimiter`, `Redis`, `UserDirectories`                                                     | Limits, Redis, folders |
|  [40]   | `process`       | `ChildProcess`, `ChildProcessSpawner`, `CommandLine`                                          | Processes, quoting     |
|  [41]   | `reactivity`    | `Atom`, `AtomRef`, `AtomRegistry`, `AtomHttpApi`, `AtomRpc`, `AsyncResult`, `Hydration`       | Reactive state         |
|  [42]   | `reactivity`    | `Reactivity`                                                                                  | Reads rerun by writes  |
|  [43]   | `rpc`           | `Rpc`, `RpcGroup`, `RpcSchema`, `RpcMiddleware`, `RpcMessage`, `RpcSerialization`, `OpenRpc`  | RPC contracts          |
|  [44]   | `rpc`           | `RpcServer`, `RpcClient`, `RpcClientError`, `RpcWorker`, `RpcTest`, `Utils`                   | RPC servers, clients   |
|  [45]   | `schema`        | `Model`, `VariantSchema`, `SchemaCompiler`, `SchemaJITCompiler`, `SchemaAOTCompiler`          | Row models, compilers  |
|  [46]   | `socket`        | `Socket`, `SocketServer`                                                                      | Two-way connections    |
|  [47]   | `sql`           | `SqlClient`, `Statement`, `SqlSchema`, `SqlModel`, `SqlResolver`, `SqlStream`, `SqlError`     | Queries, repositories  |
|  [48]   | `sql`           | `Migrator`, `SqlConnection`                                                                   | Migrations, drivers    |
|  [49]   | `testing`       | `TestConsole`, `TestSchema`, `TestTerminal`                                                   | Fakes, schema checks   |
|  [50]   | `workers`       | `Worker`, `WorkerRunner`, `WorkerError`, `Transferable`, `SharedMemory`                       | Work on other threads  |
|  [51]   | `workflow`      | `Workflow`, `Activity`, `DurableClock`, `DurableDeferred`, `DurableQueue`, `WorkflowEngine`   | Steps that resume      |
|  [52]   | `workflow`      | `WorkflowProxy`, `WorkflowProxyServer`                                                        | Remote execution       |

Modules absent from family entries:
- `effect/schema/SchemaJITCompiler/enable` compiles decoders at first use, imported before any schema use
- `effect/schema/SchemaAOTCompiler/Build` builds decoders for hosts blocking `new Function`, over `effect/schema/SchemaCompiler/runtime`
- `effect/sql/MigratorFileSystem` loads migrations from a folder
- `effect/http/MultipartParser/HeadersParser` and `effect/http/MultipartParser/Search` parse multipart bytes

Family rules:
- `HttpApi`, `RpcGroup`, `EventGroup`, `Entity`, and `Workflow` type handlers and clients, `Toolkit` handlers, and `GraphQLGroup` clients
- `HttpApi` describes endpoints any HTTP client calls, and `RpcGroup` procedures Effect clients call over HTTP, sockets, stdio, or workers
- `PersistedCache` keeps results, `PersistedQueue` jobs, `Workflow` steps, and `EventLog` offline writes across restarts on a durable layer
- `Entity` keeps state in memory while active, and `ClusterSchema.Persisted` stores its messages
- `DurableQueue` returns a job result to a waiting `Workflow`, and `PersistedQueue` runs jobs nothing waits on
- `PersistedQueue` and `DurableQueue` deliver at least once, and handlers accept a repeated job
- `Ini`, `Json5`, `Jsonc`, and `Toml` only parse, `Yaml` prints without comments, and edits keeping both take a layout-preserving package
- `Base64.decodeLenient` reads either alphabet with or without padding, and `encodeUnpadded` and `Base64Url.encodePadded` set padding on output
- `HttpClient` takes `withRateLimiter`, `retryTransient`, then `withCircuitBreaker`, as an open circuit skips retries
- `withRateLimiter` retries `429` responses without limit unless `times` is set
- `Aead` encrypts data, `Cipher` needs `Mac` for integrity, and `Password` stores passwords
- `HttpApiTest`, `RpcTest`, `McpTest`, `ChatTest`, `TestRunner`, and in-memory store layers replace mocks

## [04]-[EXPERIMENTAL_FAMILIES]

Modules and exports of `effect/<family>`:

| [INDEX] | [FAMILY]          | [NAMES]                                                                                       | [USE]                |
| :-----: | :---------------- | :-------------------------------------------------------------------------------------------- | :------------------- |
|  [01]   | `ai`              | `AgUi`, `AgUiSchema`, `AgUiServer`, `McpClient`, `McpClientError`                             | AG-UI, MCP clients   |
|  [02]   | `encoding`        | `Xml`, `Zip`                                                                                  | Streamed XML, ZIP    |
|  [03]   | `graphql`         | `GraphQL`, `GraphQLGroup`, `GraphQLClient`, `GraphQLClientError`, `GraphQLProtocol`           | Typed operations     |
|  [04]   | `graphql`         | `GraphQLMiddleware`, `GraphQLResolver`                                                        | Middleware, batching |
|  [05]   | `http`            | `HttpClient.{withCircuitBreaker,circuitBreakerClassifier}`                                    | Failing hosts        |
|  [06]   | `net`             | `AddressResolver`, `Dns`, `Host`, `NetAddress.{familyOf,isFamily,scopeIdFromInterface}`       | Names, endpoints     |
|  [07]   | `net`             | `NetAddress.{isScopedIpv6Literal,scopedIpv6LiteralFromString,scopedIpv6LiteralFromInput}`     | Zoned IPv6 literals  |
|  [08]   | `persistence`     | `CircuitBreaker`                                                                              | Failing dependencies |
|  [09]   | `protobuf`        | `ProtobufDescriptor`, `ProtobufDescriptorProto`, `ProtobufMessage`                            | Protobuf messages    |
|  [10]   | `protobuf`        | `ProtobufReader`, `ProtobufWriter`                                                            | Protobuf wire format |
|  [11]   | `socket`          | `DatagramSocket`                                                                              | UDP                  |
|  [12]   | `ui`              | `Component`, `View`, `Command`, `Subscription`, `Mount`, `Feature`, `Renderer`, `Head`        | State, views         |
|  [13]   | `ui`              | `Route`, `Router`, `RouterStack`, `Query`, `QueryPersistence`, `UiHttpApi`, `UiRpc`, `UiAtom` | Routes, fetched data |
|  [14]   | `ui`              | `UiSchema`, `UiStruct`, `Validation`, `Virtualizer`, `MessageLog`                             | Models, forms, logs  |
|  [15]   | `ui/html`         | `Html`, `HtmlCommand`, `HtmlSubscription`, `HtmlMount`, `HtmlKeyboard`, `HtmlFiles`           | Elements, events     |
|  [16]   | `ui/html`         | `BrowserHost`, `BrowserRouter`, `HtmlScheduler`, `HtmlHead`, `HtmlServer`, `HtmlHydrate`      | Browser, server HTML |
|  [17]   | `ui/html`         | `Canvas`, `HtmlImages`, `Markdown`, `MarkdownParser`                                          | Canvas, images, text |
|  [18]   | `ui/kit`          | `AlertDialog`, `Dialog`, `Drawer`, `Popover`, `PreviewCard`, `Tooltip`, `Toast`, `Toaster`    | Overlays             |
|  [19]   | `ui/kit`          | `Menu`, `Menubar`, `ContextMenu`, `NavigationMenu`, `NavigationLinks`, `Tabs`, `Toolbar`      | Menus, navigation    |
|  [20]   | `ui/kit`          | `Button`, `Toggle`, `ToggleGroup`, `Switch`, `Checkbox`, `CheckboxGroup`, `RadioGroup`        | Buttons, choices     |
|  [21]   | `ui/kit`          | `Form`, `Field`, `Fieldset`, `Input`, `NumberField`, `OTPField`, `FileDrop`, `Slider`         | Form input           |
|  [22]   | `ui/kit`          | `Select`, `Combobox`, `Autocomplete`, `Calendar`, `RangeCalendar`, `DateField`, `DatePicker`  | Options, dates       |
|  [23]   | `ui/kit`          | `TimeField`, `Accordion`, `Collapsible`, `Separator`, `Avatar`, `Meter`, `Progress`           | Panels, meters, time |
|  [24]   | `ui/kit`          | `Sortable`, `SortableGroup`, `SortableList`, `Swipe`, `VirtualGrid`, `VirtualList`            | Dragging, long lists |
|  [25]   | `ui/kit`          | `Positioning`, `Dismissal`, `ListNavigation`, `Typeahead`, `VirtualKeyboard`                  | Custom widgets       |
|  [26]   | `ui/kit`          | `DirectionProvider`, `ScrollArea`                                                             | Direction, scrolling |
|  [27]   | `ui/testing`      | `Story`, `Scene`, `Play`, `Case`, `Steps`, `Locator`, `TestHost`, `TestQuery`                 | Tests without a page |
|  [28]   | `ui/html/testing` | `HtmlScene`, `HtmlPlay`, `HtmlLocator`, `BrowserCase`, `Ssr`, `TestHtmlHost`                  | HTML and hydration   |
|  [29]   | `ui/html/testing` | `TestAnimationFrames`, `TestFiles`, `TestGlobalEvents`, `TestImages`, `TestMediaQueries`      | Fake page services   |

Modules absent from `effect/ui/html`:
- `effect/ui/html/HtmlServerHttp` serves a routed app's pages through `HttpRouter`
- `effect/ui/html/HtmlServerVite` renders and prerenders pages in Vite, typed by `effect/ui/html/HtmlServerViteDocument`
- `effect/ui/html/MarkdownVite` compiles imported `.md` files, typed by `effect/ui/html/MarkdownContent`

Interface rules:
- Components change their model in `update` and run effects as a `Command`, `Subscription`, or `Mount`
- `ui/kit` components hold behavior and ARIA, callers draw markup and styles, and each name imports as its component
- `UiHttpApi` and `UiRpc` derive queries and commands from a contract, and `UiAtom` shares state other code owns
- Server state is public, and holds models, provider reports, settled queries, and root props under `includeProps`
- `effect/reactivity` `Hydration` moves serializable atoms from server to browser, as server state omits atom values
- `Schema.Redacted` in a model, query, or props schema keeps its instance, query, or props out of server state
- `Story` tests `update`, `Scene` a view, `Play` a running tree, `HtmlScene` and `HtmlPlay` their HTML events, and `Ssr` hydration

## [05]-[PACKAGES]

Packages under `@effect/`:

| [INDEX] | [STABILITY]  | [PACKAGES]                                                                            | [USE]                             |
| :-----: | :----------- | :------------------------------------------------------------------------------------ | :-------------------------------- |
|  [01]   | Unstable     | `ai-amazon-bedrock`, `ai-anthropic`, `ai-openai`, `ai-openai-compat`, `ai-openrouter` | `LanguageModel` providers         |
|  [02]   | Unstable     | `ai-cloudflare`, `ai-openai`, `ai-openrouter`, `ai-typesafe`                          | `DecisionModel` providers         |
|  [03]   | Unstable     | `ai-openai`, `ai-openrouter`                                                          | `TranscriptionModel` providers    |
|  [04]   | Unstable     | `ai-openai`, `ai-openai-compat`                                                       | `EmbeddingModel` providers        |
|  [05]   | Unstable     | `chat-discord`, `chat-slack`, `chat-teams`, `chat-telegram`, `chat-whatsapp`          | `ChatAdapter` platforms           |
|  [06]   | Unstable     | `platform-node`, `platform-node-shared`, `platform-bun`, `platform-deno`              | Host services                     |
|  [07]   | Unstable     | `platform-browser`                                                                    | IndexedDB, clipboard, workers     |
|  [08]   | Experimental | `platform-cloudflare`                                                                 | Entities, workflows, queues       |
|  [09]   | Unstable     | `sql-pg`, `sql-pglite`, `sql-mysql2`, `sql-mssql`, `sql-clickhouse`                   | `SqlClient` drivers               |
|  [10]   | Unstable     | `sql-libsql`, `sql-d1`, `sql-sqlite-node`, `sql-sqlite-bun`, `sql-sqlite-do`          | SQLite on servers and Workers     |
|  [11]   | Unstable     | `sql-sqlite-wasm`, `sql-sqlite-react-native`                                          | SQLite in browsers and on phones  |
|  [12]   | Unstable     | `opentelemetry`                                                                       | OpenTelemetry SDK layers          |
|  [13]   | Unstable     | `atom-react`, `atom-solid`, `atom-vue`                                                | `Atom` in other view libraries    |
|  [14]   | Experimental | `ui-opentui`, `ui-native`                                                             | Terminal and React Native hosts   |
|  [15]   | Experimental | `ui-devtools`                                                                         | Message log inspector, MCP server |
|  [16]   | Unstable     | `vitest`                                                                              | Effects and layers in Vitest      |
|  [17]   | Untagged     | `openapi-generator`                                                                   | Clients, contracts from OpenAPI   |
|  [18]   | Experimental | `graphql-generator`                                                                   | Operations from GraphQL documents |
|  [19]   | Untagged     | `docgen`, `doctest`                                                                   | API documents, tested examples    |
|  [20]   | Untagged     | `tsgo`, `dprint`                                                                      | Effect diagnostics, formatting    |
|  [21]   | Untagged     | `wa-sqlite`                                                                           | SQLite WASM build                 |

Modules named apart from their package:

| [INDEX] | [PACKAGE]              | [MODULES]                                                                          | [USE]                  |
| :-----: | :--------------------- | :--------------------------------------------------------------------------------- | :--------------------- |
|  [01]   | `platform-browser`     | `IndexedDb`, `IndexedDb{Database,Table,Version,QueryBuilder}`                      | Typed IndexedDB        |
|  [02]   | `platform-browser`     | `Clipboard`, `Geolocation`, `Permissions`, `BrowserStream`                         | Page APIs, events      |
|  [03]   | `platform-node`        | `NodeChildProcessProxy`, `NodeMultipartParser`, `NodeWS`                           | Node drivers           |
|  [04]   | `platform-node-shared` | `NodeHttpCompression`                                                              | Compressed responses   |
|  [05]   | `platform-cloudflare`  | `CloudflareCluster`, `CloudflareDurableObjects`, `CloudflareDurableObjectPrograms` | Entities               |
|  [06]   | `platform-cloudflare`  | `CloudflareWorkflowEngine`, `CloudflarePersistedQueue`, `CloudflareTracer`         | Workflows, jobs, spans |
|  [07]   | `sql-pg`               | `PgPool`, `PgConnection`, `PgProtocol`, `PgTypes`, `PgAuth`                        | PostgreSQL sessions    |
|  [08]   | `sql-mssql`            | `Procedure`, `Parameter`                                                           | Stored procedures      |
|  [09]   | `sql-sqlite-wasm`      | `OpfsWorker`                                                                       | Databases in OPFS      |
|  [10]   | `opentelemetry`        | `OtelTracer`, `OtelMetrics`, `OtelLogger`, `Resource`                              | SDK bridges            |
|  [11]   | `ui-opentui`           | `OpenTui`, `OpenTui{Host,Command,Keyboard,Subscription}`                           | Terminal elements      |
|  [12]   | `ui-opentui/testing`   | `OpenTuiPlay`, `OpenTuiTest`, `TestOpenTuiEvents`                                  | Terminal tests         |
|  [13]   | `ui-devtools`          | `DevTools`, `Inspector`                                                            | Page overlay           |
|  [14]   | `ui-devtools/node`     | `DevToolsServer`, `DevToolsVite`                                                   | MCP server, Vite       |
|  [15]   | `ui-native`            | `Native`, `NativeApp`, `NativeHost`, `NativeRouter`, `NativeHttpClient`            | Native elements        |
|  [16]   | `ui-native/node`       | `NativeMetro`, `NativeVitest`                                                      | Metro, Vitest setup    |
|  [17]   | `ui-native/testing`    | `TestDevice`                                                                       | Fake device            |

Modules absent from package entries:
- `@effect/opentelemetry/NodeSdk` and `@effect/opentelemetry/WebSdk` hold SDK layers, as their trace SDK peers are optional
- `@effect/platform-cloudflare/AlchemyCloudflareCluster` deploys a cluster through Alchemy
- `@effect/ui-devtools/DevToolsHeadless` sends message logs of apps on hosts without a DOM to an inspector
- `@effect/vitest/utils` holds assertions, and `@effect/platform-node/Undici` re-exports `undici`
- `@effect/ui-native/networking` installs `fetch` and `WebSocket` globals, and `@effect/ui-native/assets` types image imports

Package rules:
- `ai-*` packages hold `<Provider>Client`, a module per model kind, and modules for provider configuration, tools, and errors
- `chat-*` packages hold `<Platform>Chat`, and `SlackWebApi`, `TelegramBotApi`, `WhatsAppGraphApi`, and `WhatsAppUpdate` type platform APIs
- `sql-*` packages hold `<Driver>Client` and `<Driver>Migrator`, and `sql-d1` holds no migrator
- `platform-{node,bun,deno,browser}` modules prefix a service with their host (`NodeHttpServer`, `BunRedis`, `BrowserWorker`)
- `ui-native/kit` holds native controls, gestures, and device APIs, and `atom-*` packages hold hooks and registry providers
- `Dns`, `AddressResolver`, and `DatagramSocket` modules of `platform-*` packages are experimental
- Libraries read services from context, and a program's main module supplies them from one platform package and its drivers
- `effect/observability` exports telemetry without an SDK, and `opentelemetry` bridges programs that run an OpenTelemetry SDK
- Generators write clients for APIs others own, and contracts in `effect` cover APIs both sides import
