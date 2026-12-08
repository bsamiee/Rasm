# [NODE_27]

Pinned Node 27 alpha (`v27.0.0-alpha.0.2.0`, V8 `15.6.75.60-node.14`, OpenSSL `4.1.0`, SQLite `3.54.1`) runtime primitives, CLI flags, host compatibility boundaries, and `@types/node` patch.

## [01]-[TYPE_STRIPPING]

Node 27 strips TypeScript type annotations by default using `amaro@1.3.0`:
- `--experimental-strip-types` is enabled by default (`--no-strip-types` disables it)
- `--experimental-transform-types` is removed (`bad option`), so Node refuses non-erasable syntax (`enum`, runtime `namespace`, parameter properties)
- Workspace `tsconfig.base.json` sets `erasableSyntaxOnly: true` so every `.ts` file runs directly in Node without a transpile step
- `exports` in workspace `package.json` point directly to `.ts` sources so Node, `tsc`, and Vite resolve sibling source without a prior build

## [02]-[V8_PRIMITIVES]

V8 `15.6.75.60-node.14` globals empirically verified in pinned Node 27 versus stage-3 declarations `lib: ["esnext"]` exposes without V8 implementation:

| [INDEX] | [STATUS] | [PRIMITIVES]                                                                                     |
| :-----: | :------- | :----------------------------------------------------------------------------------------------- |
|  [01]   | Live     | `Temporal` (`Temporal.Instant`, `PlainDate`, `ZonedDateTime`, `Duration`)                        |
|  [02]   | Live     | `Iterator.zip`, `Iterator.zipKeyed`, `Iterator.concat`, iterator helpers (`map`, `toArray`)      |
|  [03]   | Live     | `Map.prototype.getOrInsert`, `getOrInsertComputed`, `WeakMap.prototype.getOrInsert*`             |
|  [04]   | Live     | `Math.sumPrecise`, `Float16Array`, `Error.isError`, `RegExp.escape`, `Promise.try`               |
|  [05]   | Live     | `Uint8Array.fromBase64`, `Uint8Array.fromHex`, `toBase64`, `toHex`                               |
|  [06]   | Live     | `DisposableStack`, `AsyncDisposableStack`, `using`, `await using`, `Array.fromAsync`             |
|  [07]   | Live     | `Set` methods (`union`, `difference`, `isSupersetOf`), `Object.groupBy`, `Intl.DurationFormat`   |
|  [08]   | Absent   | `Iterator.prototype.chunks`, `Iterator.prototype.windows`, `Promise.allKeyed`, `allSettledKeyed` |
|  [09]   | Absent   | `Math.clamp`, `Symbol.metadata`, `ShadowRealm`, TC39 Stage 3 decorator syntax                    |

## [03]-[COMPATIBILITY_BOUNDARY]

V8 15.6 globals run only in Node-only targets (`*.node.ts`, Nx plugins, CLIs, Node servers, Node tests) and stay out of shared, browser, Worker, and Adobe packages:

| [INDEX] | [HOST]               | [ENGINE_OR_COMPAT]      | [RESTRICTION]                                                                       |
| :-----: | :------------------- | :---------------------- | :---------------------------------------------------------------------------------- |
|  [01]   | Node 27              | V8 15.6                 | Live set above and `node:*` built-ins                                               |
|  [02]   | Cloudflare `workerd` | `2026-11-27`            | Lacks `Temporal`; use `effect` `DateTime` and `Duration` in shared/Worker code      |
|  [03]   | Browsers             | Chrome, Safari, Firefox | Avoid `Iterator.zip` and unshipped globals; use `Array.zip` and `effect`            |
|  [04]   | Adobe UXP            | `chrome118`             | `es2023` + `dom` + `es2024` (no `promise`); lacks `Temporal`, `Set.union`, `escape` |
|  [05]   | Adobe ExtendScript   | ES3 + `es5-shim`        | Compiles under `lib: ["es5"]`; zero ES6+ or V8 15.6 built-ins                       |

- Shared, browser, and Worker packages use `effect` `DateTime`, `Duration`, `Array.zip`, and `effect/encoding` `Zip`
- Node-only plugins and scripts use `Temporal.Instant`, `Map.getOrInsertComputed`, `Iterator.zip`, and `mkdtempDisposableSync`

## [04]-[BUILTINS]

Built-in modules new or promoted in Node 27 (`process.versions.modules = "153"`, `napi = "10"`):

| [INDEX] | [MODULE]      | [STABILITY]  | [CAPABILITIES]                                                                        |
| :-----: | :------------ | :----------- | :------------------------------------------------------------------------------------ |
|  [01]   | `node:sqlite` | Stable       | `Database` (async), `DatabaseSync`, `Statement`, `StatementSync`, `Session`, `backup` |
|  [02]   | `node:ffi`    | Experimental | `DynamicLibrary`, `dlopen`, `dlsym`, `dlclose`, typed reads (`--allow-ffi`)           |
|  [03]   | `node:vfs`    | Experimental | `VirtualFileSystem`, `MemoryProvider`, `RealFSProvider`, `ZipProvider`, `--vfs-load`  |
|  [04]   | `node:bench`  | Experimental | `bench`, `suite`, `describe`, `doNotOptimize`, `createRunner`, `--experimental-bench` |
|  [05]   | `node:sea`    | Experimental | `isSea`, `getAsset`, `getAssetAsBlob`, `getAssetKeys`, `getRawAsset`, `--build-sea`   |
|  [06]   | `node:zlib`   | Experimental | `ZipFile`, `ZipEntry`, `ZipBuffer`, `createZipArchive`, `createZipArchiveSync`        |

Built-in usage rules:
- `node:sqlite` (SQLite `3.54.1`) emits no `ExperimentalWarning`, backs `@effect/sql-sqlite-node`, and provides async `Database`
- `node:ffi` replaces spawned macOS shell tools (`defaults`, `sw_vers`, Cocoa queries) via one service over a `DynamicLibrary` symbol image
- `effect/encoding` `Zip` builds and reads ZIP archives on every host, as `node:zlib` ZIP members emit `ExperimentalWarning`
- `node:fs` `mkdtempDisposableSync` integrates with `using` and `Effect.acquireDisposable` to delete temporary test directories automatically
- `node:module` `findPackageJSON` and `node:crypto` `hash` replace custom manifest walks and third-party hashing packages on Node
- `--build-sea` with `useCodeCache` writes `node:sea:compile-cache` entries that no Node 27 release reads at startup, so single executables cache through `NODE_COMPILE_CACHE` until Node ships that reader

## [05]-[FLAGS_AND_DIAGNOSTICS]

Process timeout, configuration, inspector probe mode, and source map scopes in Node 27:

| [INDEX] | [FLAG_OR_COMMAND]                                       | [BEHAVIOR]                                                               |
| :-----: | :------------------------------------------------------ | :----------------------------------------------------------------------- |
|  [01]   | `--process-timeout=<ms>`                                | Prints active handles explaining why the process stayed alive on timeout |
|  [02]   | `--process-timeout-worker-stacks`                       | Includes Worker thread JS stacks when `--process-timeout` triggers       |
|  [03]   | `--report-on-process-timeout`                           | Writes a diagnostic report when `--process-timeout` expires              |
|  [04]   | `--config-file=<path>`                                  | Loads CLI flags from JSON; rejected inside `NODE_OPTIONS`                |
|  [05]   | `node inspect --probe <file>:<line>[:<col>] --expr <e>` | Non-interactive probe (`--cond`, `--max-hit`, `--json`, `--preview`)     |
|  [06]   | `--enable-source-maps` / `SourceMap`                    | Lazily decodes ECMA-426 `scopes` and `ranges` for stack-frame resolution |

Diagnostics rules in workspace runs:
- Root `vitest.config.ts` injects `--process-timeout=<2*LIMIT>ms` and `--process-timeout-worker-stacks` into Node suites unless inspecting
- Passing `--config-file` inside `NODE_OPTIONS` fails (`--config-file= is not allowed in NODE_OPTIONS`); pass it as a direct CLI flag alone
- `node inspect --probe` attaches to a launched script, `--pid <pid>`, or `--host`/`--port` inspector without pausing in a REPL
- `@rasm/telemetry` decodes external source maps lazily on first error instead of enabling `--enable-source-maps` globally on every startup

## [06]-[TYPES_PATCH]

`.config/patches/@types__node@26.6.11.patch` bridges declarations missing from `@types/node@26.6.11` for Node 27 runtime APIs:
- `node:ffi`: adds `DynamicLibrary.functions`, `DynamicLibrary.toFunction`, and widens `ArgumentTypeMap['bigint']` to `number | bigint`
- `node:net`: adds `ListenOptions.fd?: number | undefined` for socket activation
- `node:zlib`: adds `[Symbol.dispose]()` and `[Symbol.asyncDispose]()` on `ZipFile` for `using` and `Effect.acquireDisposable`
- Delete `.config/patches/@types__node@26.6.11.patch` once `@types/node` publishes Node 27 declarations containing all four members
