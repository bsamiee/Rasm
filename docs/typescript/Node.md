# [NODE]

Node runtime execution, multi-runtime `.node.ts` boundaries, built-in modules, `effect/encoding` `Zip`, diagnostics flags, and `@types/node` patches.

## [01]-[TYPE_STRIPPING_AND_SUFFIXES]

Node strips TypeScript type annotations by default and loads workspace source modules directly:
- Type stripping runs by default (`--no-strip-types` disables it) and rejects non-erasable syntax (`enum`, runtime `namespace`, parameter properties)
- Workspace packages export `.ts` source, so Node, `tsc`, and Vite resolve sibling packages without a build
- Workspace packages link by pnpm symlink, so Node strips their real paths outside `node_modules` without `--experimental-strip-private-modules`
- `^codegen` prepares `@rasm/harfbuzz` engine modules and `@rasm/icu` distribution files before downstream tasks read them
- Vite waits for implicit dependencies and packages with no exports or with exports missing from both source and generated files
- Nx resolves workspace plugin executors from source before `executors.json` `./dist/...` paths (`schema-utils.js` `resolveImplementation`)
- Nx loads plugin `.ts` through native stripping, so `./dist/` paths serve only the published tarball and no setup build exists
- [Nx pack executor](../TypeScript.md#05-publishing) points package exports and imports at compiled modules
- Host suffixes (`.node.ts`, `.es5.ts`) belong only in multi-runtime packages (`./package.node` -> `./package.node.ts`)
- Modules reading files through Effect's `FileSystem` and `Path` alone take no `.node` suffix, as each host supplies both services
- Folders `.config/typescript/node.json` lists whole omit runtime suffixes
- Imports `with { type: 'text' }` load a file as a string without a flag, and warn once per process

## [02]-[RUNTIME_PRIMITIVES]

V8 runtime globals available in Node versus stage-3 declarations `lib: ["esnext"]` exposes without engine implementation:

| [INDEX] | [STATUS] | [PRIMITIVES]                                                                                              |
| :-----: | :------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | Live     | `Temporal` (`Temporal.Instant`, `PlainDate`, `ZonedDateTime`, `Duration`)                                 |
|  [02]   | Live     | `Iterator.{zip,zipKeyed,concat}`, `Iterator.prototype.{map,toArray,join,includes}`                        |
|  [03]   | Live     | `Map.prototype.getOrInsert`, `getOrInsertComputed`, `WeakMap.prototype.getOrInsert*`                      |
|  [04]   | Live     | `Math.sumPrecise`, `Float16Array`, `Error.isError`, `RegExp.escape`, `Promise.try`                        |
|  [05]   | Live     | `Uint8Array.fromBase64`, `Uint8Array.fromHex`, `toBase64`, `toHex`                                        |
|  [06]   | Live     | `DisposableStack`, `AsyncDisposableStack`, `using`, `await using`, `Array.fromAsync`                      |
|  [07]   | Live     | `Set.prototype.{union,difference,isSubsetOf,isSupersetOf}`, `{Map,Object}.groupBy`, `Intl.DurationFormat` |
|  [08]   | Live     | `URLPattern`, `JSON.rawJSON`, `JSON.isRawJSON`, `Atomics.pause`, `Math.f16round`                          |
|  [09]   | Absent   | `Iterator.prototype.chunks`, `Iterator.prototype.windows`, `Promise.allKeyed`, `allSettledKeyed`          |
|  [10]   | Absent   | `Math.clamp`, `Symbol.metadata`, `ShadowRealm`, TC39 Stage 3 decorator syntax                             |

## [03]-[COMPATIBILITY_BOUNDARY]

Node V8 globals run only in Node targets (`*.node.ts`, Nx plugins, CLIs, Node servers, Node tests) and stay out of shared, browser, Worker, and Adobe packages:

| [INDEX] | [HOST]               | [ENGINE_OR_COMPAT]      | [RESTRICTION]                                                                      |
| :-----: | :------------------- | :---------------------- | :--------------------------------------------------------------------------------- |
|  [01]   | Node                 | Current V8              | Live set above and `node:*` built-ins                                              |
|  [02]   | Cloudflare `workerd` | Compatibility date      | Lacks `Temporal`; use `effect` `DateTime` and `Duration` in shared and Worker code |
|  [03]   | Browsers             | Chrome, Safari, Firefox | Safari lacks `Iterator.{zip,zipKeyed}`, use `Array.zip` and `effect`               |
|  [04]   | Adobe UXP            | `UxpManifest.engine`    | `host.ts` loads iterator, set and promise polyfills. Use `DateTime` for time       |
|  [05]   | Adobe ExtendScript   | ES3 + `es5-shim`        | Compiles under `lib: ["es5"]`; zero ES6+ or modern V8 built-ins                    |

Runtime selection rules:
- The [UXP compiler settings](../../libs/typescript/adobe/platform/uxp/tsconfig.base.json) select built-in declarations for plug-ins
- Shared, browser, and Worker packages use `effect` `DateTime`, `Duration`, `Array.zip`, and `effect/encoding` `Zip`
- Programs state a value their own process holds (`process.version`, `os.release()`) in place of starting Node to print it
- Node plugins and scripts use `Temporal.Instant`, `Map.getOrInsertComputed`, `Iterator.zip`, and `mkdtempDisposableSync`

## [04]-[BUILTINS_AND_ARCHIVES]

Node built-in modules and archive standardization across hosts:

| [INDEX] | [MODULE]      | [STABILITY]  | [CAPABILITIES]                                                                        |
| :-----: | :------------ | :----------- | :------------------------------------------------------------------------------------ |
|  [01]   | `node:sqlite` | Stable       | `DatabaseSync`, `StatementSync`, `Session`, `backup`                                  |
|  [02]   | `node:ffi`    | Experimental | `DynamicLibrary`, `dlopen`, `dlsym`, `dlclose`, typed reads (`--allow-ffi`)           |
|  [03]   | `node:vfs`    | Experimental | `VirtualFileSystem`, `MemoryProvider`, `RealFSProvider`, `ZipProvider`, `--vfs-load`  |
|  [04]   | `node:bench`  | Experimental | `bench`, `suite`, `describe`, `doNotOptimize`, `createRunner`, `--experimental-bench` |
|  [05]   | `node:sea`    | Experimental | `isSea`, `getAsset`, `getAssetAsBlob`, `getAssetKeys`, `getRawAsset`, `--build-sea`   |
|  [06]   | `node:zlib`   | Experimental | `ZipFile`, `ZipEntry`, `ZipBuffer`, `createZipArchive`, `createZipArchiveSync`        |

Built-in usage rules:
- `effect/encoding` `Zip` handles ZIP archives across hosts (`Zip.encode()` / `Zip.decode()`), replacing `zip` subprocesses and third-party packages
- `node:sqlite` emits no `ExperimentalWarning`, backs `@effect/sql-sqlite-node`, and is synchronous apart from `backup`
- `node:sqlite` renamed its classes `Database` and `Statement`, and `@types/node` declares `DatabaseSync` and `StatementSync` alone
- `node:ffi` replaces spawned macOS shell tools (`defaults`, `sw_vers`, Cocoa queries) via one service over a `DynamicLibrary` symbol image
- `node:fs` `mkdtempDisposableSync` integrates with `using` and `Effect.acquireDisposable` to delete temporary test directories automatically
- `node:module` `findPackageJSON` and `node:crypto` `hash` replace custom manifest walks and third-party hashing packages on Node
- `@rasm/vite/single-executable` packs VFS via `effect/encoding` `Zip`, builds via `--build-sea`, and signs macOS binaries
- `useCodeCache` with `useVfs` embeds compiled code Node never reads at startup, so `@rasm/vite/single-executable` leaves it out
- Its executables call `enableCompileCache()` first, keeping compiled code between starts in `NODE_COMPILE_CACHE` or the temporary folder

## [05]-[FLAGS_AND_DIAGNOSTICS]

Inspector probe mode, source maps, and Vitest worker execution:

| [INDEX] | [FLAG_OR_COMMAND]                                       | [BEHAVIOR]                                                               |
| :-----: | :------------------------------------------------------ | :----------------------------------------------------------------------- |
|  [01]   | `node inspect --probe <file>:<line>[:<col>] --expr <e>` | Non-interactive probe (`--cond`, `--max-hit`, `--json`, `--preview`)     |
|  [02]   | `--enable-source-maps` / `SourceMap`                    | Lazily decodes ECMA-426 `scopes` and `ranges` for stack-frame resolution |

Diagnostics in workspace runs:
- Vitest defaults to isolated forks, and each `vitest.config.ts` calls a preset from `@rasm/testing/vitest/config` or `@rasm/bench/vitest`
- Passing `--config-file` inside `NODE_OPTIONS` fails (`--config-file= is not allowed in NODE_OPTIONS`); pass it as a direct CLI flag
- `node inspect --probe` attaches to a launched script, `--pid <pid>`, or `--host`/`--port` inspector without pausing in a REPL
- Node names original positions in every stack it formats for modules loaded after `--enable-source-maps` or `module.setSourceMapsSupport(true)`
- Bundled Node outputs set `--enable-source-maps` in launch flags (SEA `execArgv`), and type-stripped `.ts` needs no map, as stripping keeps positions

## [06]-[TYPES_PATCH]

`.config/patches/pnpm/` `@types/node` patch (row in `pnpm-workspace.yaml`) bridges declarations missing from upstream `@types/node`:
- `node:ffi`: widens `ArgumentTypeMap['bigint']` to `number | bigint`
- `node:net`: adds `ListenOptions.fd?: number | undefined` for socket activation
- `node:zlib`: adds `[Symbol.dispose]()` and `[Symbol.asyncDispose]()` on `ZipFile` for `using` and `Effect.acquireDisposable`
- Delete the `@types/node` patch once upstream `@types/node` declares each bridged member
