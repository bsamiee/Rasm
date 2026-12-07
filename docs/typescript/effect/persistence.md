# [EFFECT_PERSISTENCE]

Key-value storage, backed caches, durable queues, rate limiters, circuit breakers, Redis, and OS user directories over `effect/persistence` 4.2.1.

## [01]-[CORE_MODULES]

`effect/persistence` exports 9 modules:

| [INDEX] | [MODULE]          | [ROLE]                                                                                                             |
| :-----: | :---------------- | :----------------------------------------------------------------------------------------------------------------- |
|  [01]   | `KeyValueStore`   | Typed string/binary KV service (`layerMemory`, `layerFileSystem`, `layerSql`, `layerStorage`, `toSchemaStore`)     |
|  [02]   | `Persistence`     | `Persistence` and `BackingPersistence` (`layerMemory`, `layerKvs`, `layerRedis`, `layerSql`, `layerSqlMultiTable`) |
|  [03]   | `Persistable`     | Schema-tagged request/result keys stored in `Persistence` and `PersistedCache`                                     |
|  [04]   | `PersistedCache`  | TTL-backed distributed cache wrapping `Persistence` (`make`, `get`, `invalidate`)                                  |
|  [05]   | `PersistedQueue`  | Durable work queue (`make`, `layer`, `layerCleanup`, `isDeadLetterCause`, SQL/Redis/memory stores)                 |
|  [06]   | `RateLimiter`     | Distributed fixed-window and adaptive rate limiting (`layer`, `sleep`, `makeWithRateLimiter`)                      |
|  [07]   | `CircuitBreaker`  | Distributed circuit breaker (`make`, `layer`, `consecutive`, `rate`, `Classifier`, memory/Redis stores)            |
|  [08]   | `Redis`           | Abstract Redis client service implemented by `@effect/platform-node/NodeRedis` over `redis`                        |
|  [09]   | `UserDirectories` | Cross-platform XDG/macOS/Windows user dirs (`make`, `layer`, `layerPlatform`; replaces `env-paths`)                |

## [02]-[SQL_QUEUE_AND_RESILIENCE]

`PersistedQueue` SQL deployment separates DDL migrations from worker runtime privileges:
- Run `PersistedQueue.layerMigrationsSql(options)` or pass `PersistedQueue.migrationsSql(options)` to `Migrator` during deploy
- Provide `PersistedQueue.layerStorageSql(options)` to workers with table-only DML privileges (`layerStoreSql` combines both for single-role setups)
- `PersistedQueue.layerCleanup` periodically reaps completed or dead-lettered rows; `isDeadLetterCause` identifies permanent failures
- `PersistedQueue.layerStoreMemory` serves tests and `layerStoreRedis` serves Redis-backed deployments

`RateLimiter` and `CircuitBreaker` operational details:
- `RateLimiter` runs fixed or adaptive (`"inactive"`, `"cooldown"`, `"learning"`, `"learned"`) pacing on memory or Redis stores
- `RateLimiterError` holds `RateLimitExceeded` or `RateLimitStoreError`
- `CircuitBreaker` trips via `consecutive(failures)` or sliding `rate(options)` policies with custom exit `Classifier` hooks
- `CircuitBreakerError` distinguishes `CircuitOpen`, `CircuitHalfOpen`, and `CircuitBreakerStoreError`
- Oxlint blocks `env-paths`; resolve per-user config, cache, and data directories through `UserDirectories`
