# [DURABLE]

## [01]-[SELECTION]

Work surviving restarts or coordinating across processes selects its family by execution model:

| [INDEX] | [WORK]                                      | [FORM]                                        |
| :-----: | :------------------------------------------ | :-------------------------------------------- |
|  [01]   | Single job per element, no step replay      | `PersistedQueue` (`effect/persistence`)       |
|  [02]   | Multi-step replay from stored `Exit` values | `Workflow` and `Activity` (`effect/workflow`) |
|  [03]   | Workflow step dispatched to worker pools    | `DurableQueue.process`, `DurableQueue.worker` |
|  [04]   | Addressable state sharded across runners    | `Entity` (`effect/cluster`)                   |
|  [05]   | One process-wide task across a cluster      | `Singleton.make`, `ClusterCron.make`          |
|  [06]   | Local-first state synced across devices     | `EventLog` (`effect/eventlog`)                |

## [02]-[WORKFLOWS]

`effect/workflow` records each `Activity` `Exit` to replay stored outcomes in place of re-executing completed side effects:

```ts
const FulfillOrder = Workflow.make('FulfillOrder', { payload: { orderId: Schema.String }, idempotencyKey: ({ orderId }) => orderId, error: FulfillmentError });

const FulfillOrderLive = FulfillOrder.toLayer(({ orderId }) =>
    Activity.make({ name: 'reserve', success: Schema.Array(Schema.String), execute: reserveStock(orderId) }).pipe(
        Workflow.withCompensation((reservations) => releaseStock(orderId, reservations)),
        Effect.andThen(Activity.make({ name: 'charge', error: FulfillmentError, execute: chargeOrder(orderId) })),
    ),
);
```

`reserveStock`, `releaseStock`, and `chargeOrder` perform side effects; failed `charge` runs compensation over stored reservation identifiers:
- Activities suspended on child workflows or durable clocks rerun their body on replay; keep pre-suspension code idempotent
- Register `Workflow.withCompensation` on top-level workflow steps alone, never inside an `Activity`
- `execute(payload, { discard: true })` returns an execution identifier accepted by `poll`, `resume`, and `interrupt`
- `DurableClock.sleep({ name, duration })` persists timers across restarts; durations at or below `inMemoryThreshold` (60 seconds) sleep in memory
- `DurableDeferred.await(deferred)` suspends execution until external callers resolve `DurableDeferred.token` with `DurableDeferred.succeed`
- `DurableQueue.process(queue, payload)` waits until `DurableQueue.worker(queue, handler)` stores the `Exit`; dead-lettered items park until requeued
- `WorkflowProxy` and `WorkflowProxyServer` derive and mount `HttpApi` or `RpcGroup` trigger, status, and resume endpoints
- `ClusterWorkflowEngine.layer` backs workflows on cluster entity mailboxes; `WorkflowEngine.layerMemory` serves in-memory tests

## [03]-[CLUSTER]

`effect/cluster` implements sharded virtual actors, durable messaging, singletons, cron jobs, and runner orchestration:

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
- `Entity.make(type, rpcGroup).toLayer(handlers, { maxIdleTime })` processes one message at a time per entity identifier and passivates idle entities
- `Rpc.fork` runs an entity handler concurrently outside its mailbox queue; `Entity.client` creates typed per-entity clients
- Entity messages stay volatile without `ClusterSchema.Persisted`; `DeliverAt` schedules delivery and `MessageRetention` bounds retention
- `EntityProxy` and `EntityProxyServer` expose entity RPC groups directly on `HttpApi` routers
- `Singleton.make` runs one effect on a single shard owner; `ClusterCron.make` schedules distributed cron jobs on a singleton
- `SqlMessageStorage` and `SqlRunnerStorage` store mailboxes, replies, and shard leases over any `SqlClient`
- `SocketRunner` and `HttpRunner` connect distributed nodes (`K8sHttpClient` discovers Kubernetes pods); `SingleRunner.layer()` runs in one process

## [04]-[EVENTLOG]

`effect/eventlog` provides local-first and SQL-backed event journals with optional client-side encryption:

| [INDEX] | [GROUP]    | [MODULES]                                                                                                    |
| :-----: | :--------- | :----------------------------------------------------------------------------------------------------------- |
|  [01]   | Schema     | `Event`, `EventGroup`, `EventRow`, `EventLogMessage`                                                         |
|  [02]   | Client log | `EventLog`, `EventJournal`, `SqlEventJournal`, `EventLogEncryption`, `EventLogRemote`, `EventLogSessionAuth` |
|  [03]   | Servers    | `EventLogServer`, `EventLogServerEncrypted`, `EventLogServerUnencrypted`                                     |
|  [04]   | SQL server | `SqlEventLogServerEncrypted`, `SqlEventLogServerUnencrypted`                                                 |

Event log rules:
- `Event.make` and `EventGroup` declare versioned events with handlers, compaction, and reactive invalidation keys
- `EventLog` executes an event handler before committing its journal entry, committing nothing if the handler fails
- `EventLogEncryption` encrypts entries client-side before `EventLogRemote.layerEncrypted` syncs with `EventLogServerEncrypted`
- Clients construct compacted snapshots stored by the server; `EventLogSessionAuth` authenticates sync sessions
- `SqlEventJournal`, `SqlEventLogServerEncrypted`, and `SqlEventLogServerUnencrypted` persist journals and server state over `effect/sql`
