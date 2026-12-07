# [NODE_V8_AND_HOSTS]

Live V8 globals on Node, `lib: ["esnext"]` runtime traps, and cross-host capability boundaries.

## [01]-[LIVE_GLOBALS]

| [INDEX] | [GLOBAL]                                 | [BEHAVIOR]                                                                      |
| :-----: | :--------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `Temporal`                               | `Instant`, `ZonedDateTime`, `PlainDate`, `PlainTime`, `Duration`, `Now`         |
|  [02]   | `Date.prototype.toTemporalInstant`       | Converts existing `Date` instances directly into `Temporal.Instant`             |
|  [03]   | `Iterator` helpers                       | `Iterator.from`, `.map`, `.filter`, `.take`, `.drop`, `.flatMap`, `.toArray`    |
|  [04]   | `Iterator.prototype.{join,includes}`     | Joins or searches lazy iterators without intermediate array allocation          |
|  [05]   | `Iterator.{zip,zipKeyed,concat}`         | Lazy multi-iterable pairing, keyed pairing, and sequential concatenation        |
|  [06]   | `Map` / `WeakMap.prototype.getOrInsert*` | `getOrInsert(k, v)` and lazy `getOrInsertComputed(k, fn)` without double lookup |
|  [07]   | `Math.sumPrecise`                        | Shewchuk exact floating-point summation over any numeric iterable               |
|  [08]   | `Float16Array` / `Math.f16round`         | IEEE 754 binary16 typed arrays and DataView `getFloat16` / `setFloat16`         |
|  [09]   | `Error.isError`                          | Cross-context error brand check immune to prototype forgery                     |
|  [10]   | `RegExp.escape`                          | Escapes arbitrary user strings for safe `new RegExp(...)` interpolation         |
|  [11]   | `Promise.try`                            | Wraps sync-or-async callbacks, turning throws into rejections                   |
|  [12]   | `Uint8Array` base64 and hex              | `fromBase64`, `toBase64`, `fromHex`, `toHex`, `setFromBase64`, `setFromHex`     |
|  [13]   | `using` / `DisposableStack`              | Explicit resource management (`using`, `await using`, `AsyncDisposableStack`)   |
|  [14]   | `Array.fromAsync`                        | Collects async or sync iterables with optional async mapper                     |
|  [15]   | `Set` algebra                            | `union`, `intersection`, `difference`, `symmetricDifference`, subset predicates |
|  [16]   | `Object.groupBy` / `Map.groupBy`         | Single-pass partitioning into null-prototype object or `Map`                    |
|  [17]   | `Intl.DurationFormat`                    | Locale-aware duration formatting compatible with `Temporal.Duration`            |

## [02]-[ABSENT_TRAPS]

TypeScript `lib: ["esnext"]` declares stage proposals that compile cleanly yet throw `TypeError` or evaluate `undefined` in V8 at runtime.

| [INDEX] | [DECLARATION]               | [RUNTIME_FAILURE]                | [REPLACEMENT]                                      |
| :-----: | :-------------------------- | :------------------------------- | :------------------------------------------------- |
|  [01]   | `Iterator.prototype.chunks` | `TypeError: not a function`      | `Array.chunksOf` or `Stream.grouped`               |
|  [02]   | `Promise.allKeyed`          | `TypeError: not a function`      | `Effect.all(struct, { concurrency: 'unbounded' })` |
|  [03]   | `Promise.allSettledKeyed`   | `TypeError: not a function`      | `Effect.all(struct, { mode: 'result' })`           |
|  [04]   | `Symbol.metadata`           | `undefined` on V8                | Schema annotations or `Context.Reference`          |
|  [05]   | Stage 3 `@decorator`        | Rejected by `erasableSyntaxOnly` | Higher-order functions and Effect `Layer`          |

- Undeclared proposals (`Iterator.prototype.windows`, `Math.clamp`, `ShadowRealm`) fail compilation; use `Stream.sliding`, `Number.clamp`, `node:vm`

## [03]-[COMPATIBILITY_MATRIX]

Check target host support before calling V8 globals outside Node entry points.

| [INDEX] | [CAPABILITY]                     | [NODE] | [WORKERD] | [BROWSERS] |  [UXP]  | [ES5] |
| :-----: | :------------------------------- | :----: | :-------: | :--------: | :-----: | :---: |
|  [01]   | `node:*` built-ins               |  Full  |  Subset   |    None    |  None   | None  |
|  [02]   | `Temporal`                       |  Full  |   None    |  Partial   |  None   | None  |
|  [03]   | `Iterator` helpers, `zip`        |  Full  |   Full    |    Full    |  None   | None  |
|  [04]   | `Map.prototype.getOrInsert*`     |  Full  |   Full    |  Partial   |  None   | None  |
|  [05]   | `Error.isError`                  |  Full  |   Full    |    Full    |  None   | None  |
|  [06]   | `Uint8Array.{from,to}Base64/Hex` |  Full  |   Full    |    Full    |  None   | None  |
|  [07]   | `using` / `DisposableStack`      |  Full  |   Full    |  Partial   |  None   | None  |
|  [08]   | `RegExp.escape` / `Promise.try`  |  Full  |   Full    |    Full    |  None   | None  |
|  [09]   | Web Crypto (`crypto.subtle`)     |  Full  |   Full    |    Full    | Partial | None  |
|  [10]   | `fetch` / `WebSocket`            |  Full  |   Full    |    Full    | Partial | None  |

- Replace `Error.isError` with `Predicate.isError` and `Uint8Array` base64/hex helpers with `effect/encoding` in cross-host libraries
- Prefer `DateTime` from `effect` over `Temporal` when shared libraries target `workerd`, browsers, or UXP alongside Node
- Treat Cloudflare `workerd` `nodejs_compat` as a subset: `node:sqlite`, `node:ffi`, `node:vfs`, `node:sea`, and `node:worker_threads` are absent
