# [DURABLE]

## [01]-[SELECTION]

Work that survives a restart or coordinates processes selects its family by execution model:

| [INDEX] | [WORK]                                      | [FORM]                                        |
| :-----: | :------------------------------------------ | :-------------------------------------------- |
|  [01]   | Single job per element, no step replay      | `PersistedQueue` (`effect/persistence`)       |
|  [02]   | Multi-step replay from stored `Exit` values | `Workflow` and `Activity` (`effect/workflow`) |
|  [03]   | Workflow step dispatched to worker pools    | `DurableQueue.process`, `DurableQueue.worker` |
|  [04]   | Addressable state sharded across runners    | `Entity` (`effect/cluster`)                   |
|  [05]   | One process-wide task across a cluster      | `Singleton.make`, `ClusterCron.make`          |
|  [06]   | Local-first state synced across devices     | `EventLog` (`effect/eventlog`)                |

## [02]-[WORKFLOWS]

Workflows store the `Exit` of each `Activity` and replay it after a restart in place of running the step again:

```ts
import { Effect, Schema } from 'effect';
import { Activity, Workflow } from 'effect/workflow';

class OutOfStock extends Schema.TaggedError<OutOfStock>()('OutOfStock', { sku: Schema.String }) {}

const Order = Workflow.make('Order', {
    payload: { id: Schema.String, sku: Schema.String },
    idempotencyKey: ({ id }) => id,
    error: OutOfStock,
});
const OrderLive = Order.toLayer(({ id, sku }) =>
    Activity.make({ name: 'reserve', success: Schema.String, error: OutOfStock, execute: reserve(sku) }).pipe(
        Workflow.withCompensation(release),
        Effect.andThen(Activity.make({ name: 'charge', error: OutOfStock, execute: charge(id) })),
    ),
);
```

`reserve`, `release`, and `charge` are effects over the warehouse and payment services, and a failed `charge` runs `release` on the stored reservation:
- `Workflow.withCompensation` goes on a step of the workflow body, outside its `Activity`
- Activities that suspend on a child workflow or durable clock rerun their body on replay, so code before the suspension is idempotent
- `Order.execute(payload, { discard: true })` returns an execution id that `poll`, `resume`, and `interrupt` take
- `DurableClock.sleep({ name, duration })` survives a restart past `inMemoryThreshold` and sleeps in memory below it
- `DurableDeferred.await(deferred)` suspends until `DurableDeferred.succeed` resolves its `token` from outside
- `DurableQueue.process(queue, payload)` waits for the `Exit` a `DurableQueue.worker` stores, and a dead letter waits until requeued
- `WorkflowProxy` derives trigger, status, and resume endpoints, and `WorkflowProxyServer` serves them
- `ClusterWorkflowEngine.layer` runs workflows on cluster entities, `WorkflowEngine.layerMemory` in one process

## [03]-[CLUSTER]

Clusters shard entities by id across runners that share one storage:

| [INDEX] | [CONCERN]      | [MODULES]                                                                               |
| :-----: | :------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | Entities       | `Entity`, `EntityResource`, `EntityProxy`, `EntityProxyServer`                          |
|  [02]   | Singletons     | `Singleton`, `ClusterCron`                                                              |
|  [03]   | Messages       | `ClusterSchema`, `DeliverAt`, `MessageRetention`, `MessageStorage`, `SqlMessageStorage` |
|  [04]   | Runner storage | `RunnerStorage`, `SqlRunnerStorage`, `ShardingConfig`                                   |
|  [05]   | Transports     | `HttpRunner`, `SocketRunner`, `SingleRunner`, `TestRunner`, `K8sHttpClient`             |

- `Entity.make(type, rpcs)` or `Entity.fromRpcGroup(type, group)` runs one request at a time per id, and `maxIdleTime` in `toLayer` unloads it
- `Rpc.fork` runs a handler beside its entity's queue, and `entity.client` returns a typed client by id
- Messages are volatile until `ClusterSchema.Persisted`, `DeliverAt` schedules one, and `MessageRetention` bounds how long it stays
- `Singleton.make` runs an effect on one runner, and `ClusterCron.make` schedules a job on one
- `SqlMessageStorage` and `SqlRunnerStorage` keep mailboxes, replies, and shard leases over any `SqlClient`
- `SingleRunner.layer()` runs a cluster in one process, and `K8sHttpClient` finds runners among Kubernetes pods

## [04]-[EVENTLOG]

Devices write events to a local journal and sync them through a server:

| [INDEX] | [CONCERN]  | [MODULES]                                                                                                    |
| :-----: | :--------- | :----------------------------------------------------------------------------------------------------------- |
|  [01]   | Schema     | `Event`, `EventGroup`                                                                                        |
|  [02]   | Client log | `EventLog`, `EventJournal`, `SqlEventJournal`, `EventLogEncryption`, `EventLogRemote`, `EventLogSessionAuth` |
|  [03]   | Servers    | `EventLogServerEncrypted`, `EventLogServerUnencrypted`                                                       |
|  [04]   | SQL server | `SqlEventLogServerEncrypted`, `SqlEventLogServerUnencrypted`                                                 |

- `EventGroup` declares events with their handlers, compaction, and invalidation keys
- `EventLog` runs an event's handler before its journal entry commits, and a failed handler commits nothing
- `EventLogRemote.layerEncrypted` syncs entries `EventLogEncryption` encrypted on the device, and clients build the snapshots a server stores
- `EventLogSessionAuth` authenticates a sync session
