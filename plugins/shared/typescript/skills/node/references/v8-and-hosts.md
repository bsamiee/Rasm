# [NODE_V8_AND_HOSTS]

Language features by the host that runs them.

## [01]-[LIVE_GLOBALS]

Node runs these without a flag:

| [INDEX] | [GLOBAL]                                 | [BEHAVIOR]                                                                             |
| :-----: | :--------------------------------------- | :------------------------------------------------------------------------------------- |
|  [01]   | `Temporal`                               | Instants, dates, and durations, `Date.prototype.toTemporalInstant` converting a `Date` |
|  [02]   | `Iterator.prototype.{join,includes}`     | Reads a lazy iterator without an array                                                 |
|  [03]   | `Iterator.{zip,zipKeyed,concat}`         | Lockstep tuples, lockstep records, and sequences of iterables                          |
|  [04]   | `Map` / `WeakMap.prototype.getOrInsert*` | Reads or inserts in one lookup, `getOrInsertComputed` building the value               |
|  [05]   | `Math.sumPrecise`                        | Exact floating-point sum of an iterable                                                |
|  [06]   | `Float16Array` / `Math.f16round`         | Binary16 arrays, with `getFloat16` and `setFloat16` on `DataView`                      |
|  [07]   | `Error.isError`                          | Error test across contexts                                                             |
|  [08]   | `Uint8Array` base64 and hex              | `fromBase64`, `toBase64`, `fromHex`, `toHex`, `setFromBase64`, `setFromHex`            |
|  [09]   | `using` / `DisposableStack`              | Release at block end, `AsyncDisposableStack` for `await using`                         |
|  [10]   | `Intl.DurationFormat`                    | Locale text of a `Temporal.Duration`                                                   |
|  [11]   | `URLPattern`                             | Matches URLs against path and host patterns with named groups                          |
|  [12]   | `JSON.rawJSON` / `JSON.isRawJSON`        | Serializes a raw numeric literal, keeping `bigint` and decimal precision               |
|  [13]   | `Atomics.pause`                          | Spin-wait hint inside a lock loop over `SharedArrayBuffer`                             |

- `lib: ["esnext"]` declares `JSON.rawJSON` (`es2026.json`) and `Atomics.pause` (`esnext.sharedmemory`), `dom` or `@types/node` `URLPattern`

## [02]-[ABSENT_TRAPS]

`lib: ["esnext"]` declares proposals V8 lacks, so a use compiles and fails at run time:

| [INDEX] | [DECLARATION]               | [RUNTIME_FAILURE]           | [REPLACEMENT]                                      |
| :-----: | :-------------------------- | :-------------------------- | :------------------------------------------------- |
|  [01]   | `Iterator.prototype.chunks` | `TypeError: not a function` | `Array.chunksOf` or `Stream.grouped`               |
|  [02]   | `Promise.allKeyed`          | `TypeError: not a function` | `Effect.all(struct, { concurrency: 'unbounded' })` |
|  [03]   | `Promise.allSettledKeyed`   | `TypeError: not a function` | `Effect.all(struct, { mode: 'result' })`           |
|  [04]   | `Symbol.metadata`           | `undefined` on V8           | Schema annotations or `Context.Reference`          |
|  [05]   | Stage 3 `@decorator`        | `SyntaxError` at load       | Higher-order functions and Effect `Layer`          |

- `tsc` emits Stage 3 decorators unlowered under `target: "esnext"`, `erasableSyntaxOnly` accepts them, and Node's parser rejects `@`

## [03]-[COMPATIBILITY_MATRIX]

Modules shared across hosts use what each target holds:

| [INDEX] | [CAPABILITY]                       | [NODE] | [WORKERD] | [BROWSERS] |  [UXP]  | [ES5] |
| :-----: | :--------------------------------- | :----: | :-------: | :--------: | :-----: | :---: |
|  [01]   | `node:*` built-ins                 |  Full  |  Subset   |    None    |  None   | None  |
|  [02]   | `Temporal`                         |  Full  |   None    |  Partial   |  None   | None  |
|  [03]   | `Iterator` helpers, `concat`       |  Full  |   Full    |    Full    |  None   | None  |
|  [04]   | `Iterator.{zip,zipKeyed}`          |  Full  |   Full    |  Partial   |  None   | None  |
|  [05]   | `Map.groupBy`, `Object.groupBy`    |  Full  |   Full    |    Full    |  Full   | None  |
|  [06]   | `Set.prototype.{union,isSubsetOf}` |  Full  |   Full    |    Full    |  None   | None  |
|  [07]   | `Map.prototype.getOrInsert*`       |  Full  |   Full    |  Partial   |  None   | None  |
|  [08]   | `Error.isError`                    |  Full  |   Full    |    Full    |  None   | None  |
|  [09]   | `Uint8Array.{from,to}Base64/Hex`   |  Full  |   Full    |    Full    |  None   | None  |
|  [10]   | `using` / `DisposableStack`        |  Full  |   Full    |  Partial   |  None   | None  |
|  [11]   | `RegExp.escape` / `Promise.try`    |  Full  |   Full    |    Full    |  None   | None  |
|  [12]   | Web Crypto (`crypto.subtle`)       |  Full  |   Full    |    Full    | Partial | None  |
|  [13]   | `fetch` / `WebSocket`              |  Full  |   Full    |    Full    | Partial | None  |

- Shared libraries take `DateTime` over `Temporal`, `Predicate.isError` over `Error.isError`, and `effect/encoding` over `Uint8Array` base64 and hex
- Shared and browser packages use `Array.zip` over `Iterator.{zip,zipKeyed}`, Safari lacks `Iterator.zip` and `Iterator.zipKeyed`
- `workerd` lacks `node:ffi`, `node:vfs`, and `node:sea`, and constructors of `node:sqlite` and `node:worker_threads` throw
