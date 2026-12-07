# [NODE_V8_AND_HOSTS]

Live V8 globals on Node, `lib: ["esnext"]` runtime traps, and cross-host capability boundaries.

## [01]-[LIVE_GLOBALS]

| [INDEX] | [GLOBAL]                                 | [BEHAVIOR]                                                                      |
| :-----: | :--------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `Temporal`                               | `Instant`, `ZonedDateTime`, `PlainDate`, `PlainTime`, `Duration`, `Now`         |
|  [02]   | `Iterator` helpers                       | `Iterator.from`, `.map`, `.filter`, `.take`, `.drop`, `.flatMap`, `.toArray`    |
|  [03]   | `Iterator.{zip,zipKeyed,concat}`         | Lazy multi-iterable pairing, keyed pairing, and sequential concatenation        |
|  [04]   | `Map` / `WeakMap.prototype.getOrInsert*` | `getOrInsert(k, v)` and lazy `getOrInsertComputed(k, fn)` without double lookup |
|  [05]   | `Math.sumPrecise`                        | Shewchuk exact floating-point summation over any numeric iterable               |
|  [06]   | `Float16Array` / `Math.f16round`         | IEEE 754 binary16 typed arrays and DataView `getFloat16` / `setFloat16`         |
|  [07]   | `Error.isError`                          | Cross-context error brand check immune to prototype forgery                     |
|  [08]   | `RegExp.escape`                          | Escapes arbitrary user strings for safe `new RegExp(...)` interpolation         |
|  [09]   | `Promise.try`                            | Wraps sync-or-async callbacks, turning throws into rejections                   |
|  [10]   | `Uint8Array` base64 and hex              | `fromBase64`, `toBase64`, `fromHex`, `toHex`, `setFromBase64`, `setFromHex`     |
|  [11]   | `using` / `DisposableStack`              | Explicit resource management (`using`, `await using`, `AsyncDisposableStack`)   |
|  [12]   | `Array.fromAsync`                        | Collects async or sync iterables with optional async mapper                     |
|  [13]   | `Set` algebra                            | `union`, `intersection`, `difference`, `symmetricDifference`, subset predicates |
|  [14]   | `Object.groupBy` / `Map.groupBy`         | Single-pass partitioning into null-prototype object or `Map`                    |
|  [15]   | `Intl.DurationFormat`                    | Locale-aware duration formatting compatible with `Temporal.Duration`            |

## [02]-[ABSENT_TRAPS]

TypeScript `lib: ["esnext"]` declares stage proposals that throw `TypeError` or fail to parse in V8 at runtime. Use the verified replacement.

| [INDEX] | [DECLARATION]                | [RUNTIME_FAILURE]                | [REPLACEMENT]                                      |
| :-----: | :--------------------------- | :------------------------------- | :------------------------------------------------- |
|  [01]   | `Iterator.prototype.chunks`  | `TypeError: not a function`      | `Array.chunksOf` or `Stream.grouped`               |
|  [02]   | `Iterator.prototype.windows` | `TypeError: not a function`      | `Stream.sliding` or index slice helper             |
|  [03]   | `Promise.allKeyed`           | `TypeError: not a function`      | `Effect.all(struct, { concurrency: 'unbounded' })` |
|  [04]   | `Promise.allSettledKeyed`    | `TypeError: not a function`      | `Effect.all(struct, { mode: 'result' })`           |
|  [05]   | `Math.clamp`                 | `TypeError: not a function`      | `Number.clamp({ minimum, maximum })`               |
|  [06]   | `Symbol.metadata`            | `undefined` on V8                | Schema annotations or `Context.Reference`          |
|  [07]   | `ShadowRealm`                | `ReferenceError`                 | `node:vm` or `node:worker_threads`                 |
|  [08]   | Stage 3 `@decorator`         | Rejected by `erasableSyntaxOnly` | Higher-order functions and Effect `Layer`          |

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
