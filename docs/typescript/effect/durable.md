# [EFFECT_DURABLE]

Distributed sharded actors, durable workflows, and encrypted event sourcing over `effect/cluster`, `effect/workflow`, and `effect/eventlog` 4.2.1.

## [01]-[CLUSTER]

`effect/cluster` exports 40 modules implementing sharded virtual actors, durable messaging, Kubernetes discovery, and distributed cron:

| [INDEX] | [GROUP]     | [MODULES]                                                                                                 |
| :-----: | :---------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | Entities    | `Entity`, `EntityAddress`, `EntityId`, `EntityType`, `EntityResource`, `EntityProxy`, `EntityProxyServer` |
|  [02]   | Singletons  | `Singleton`, `SingletonAddress`, `ClusterCron`                                                            |
|  [03]   | Messaging   | `Envelope`, `Message`, `Reply`, `DeliverAt`, `MessageRetention`, `MessageStorage`, `SqlMessageStorage`    |
|  [04]   | Sharding    | `Sharding`, `ShardingConfig`, `ShardId`, `ShardingRegistrationEvent`, `MachineId`, `Snowflake`            |
|  [05]   | Runners     | `Runner`, `Runners`, `RunnerAddress`, `RunnerHealth`, `RunnerServer`, `RunnerStorage`, `SqlRunnerStorage` |
|  [06]   | Transports  | `HttpRunner`, `SocketRunner`, `SingleRunner`, `TestRunner`, `K8sHttpClient`, `K8sTypes`                   |
|  [07]   | Integration | `ClusterWorkflowEngine`, `ClusterSchema`, `ClusterError`, `ClusterMetrics`                                |

Cluster execution rules:
- `Entity.make(type, rpcGroup)` defines a sharded actor running on the shard owner, persisted when annotated `ClusterSchema.Persisted`
- `EntityProxy` and `EntityProxyServer` expose entity RPCs directly as `HttpApi` groups
- `SqlMessageStorage` and `SqlRunnerStorage` persist mailbox envelopes, replies, and shard leases over any `SqlClient`
- `SingleRunner` runs sharded entities in one process for local runs; `TestRunner` drives deterministic cluster suites in memory
- `ClusterCron` schedules durable cron jobs across the cluster on a `Singleton` owner

## [02]-[WORKFLOW]

`effect/workflow` exports 8 modules for crash-recoverable, replay-safe durable execution:

| [INDEX] | [MODULE]              | [ROLE]                                                                                           |
| :-----: | :-------------------- | :----------------------------------------------------------------------------------------------- |
|  [01]   | `Workflow`            | Declares typed workflow (`make`) with payload, success, error, and idempotency key               |
|  [02]   | `Activity`            | Replay-safe side-effect step (`make`, retry policies, persisted execution results)               |
|  [03]   | `DurableClock`        | Persisted timer (`sleep`) surviving worker restarts without holding memory                       |
|  [04]   | `DurableDeferred`     | Externally signalable durable promise (`make`, `await`, `done`, `token`)                         |
|  [05]   | `DurableQueue`        | Persisted inbox queue consumed inside workflow executions                                        |
|  [06]   | `WorkflowEngine`      | Abstract execution engine service (`layerMemory` for tests, `ClusterWorkflowEngine` for cluster) |
|  [07]   | `WorkflowProxy`       | Derives `HttpApi` and `RpcGroup` endpoints from workflow definitions                             |
|  [08]   | `WorkflowProxyServer` | Mounts workflow trigger, status, and resume handlers onto HTTP or RPC servers                    |

## [03]-[EVENTLOG]

`effect/eventlog` exports 15 modules for local-first and SQL-backed event journals with optional end-to-end encryption:

| [INDEX] | [GROUP]    | [MODULES]                                                                                                    |
| :-----: | :--------- | :----------------------------------------------------------------------------------------------------------- |
|  [01]   | Schema     | `Event`, `EventGroup`, `EventRow`, `EventLogMessage`                                                         |
|  [02]   | Client log | `EventLog`, `EventJournal`, `SqlEventJournal`, `EventLogEncryption`, `EventLogRemote`, `EventLogSessionAuth` |
|  [03]   | Servers    | `EventLogServer`, `EventLogServerEncrypted`, `EventLogServerUnencrypted`                                     |
|  [04]   | SQL server | `SqlEventLogServerEncrypted`, `SqlEventLogServerUnencrypted`                                                 |

EventLog mechanics:
- `Event.make` and `EventGroup` define versioned domain events with typed compaction and reactive invalidation handlers
- `EventLogEncryption` encrypts entries client-side before `EventLogRemote` syncs them with `EventLogServerEncrypted`
- `SqlEventJournal` and `SqlEventLogServerEncrypted` / `SqlEventLogServerUnencrypted` persist event logs over `effect/sql`
