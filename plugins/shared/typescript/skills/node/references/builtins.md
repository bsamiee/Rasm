# [NODE_BUILTINS]

Built-in modules that replace a package or have no Effect service.

## [01]-[DATA_AND_STORAGE]

Storage and compression run in process:

| [INDEX] | [MODULE]      | [EXPORTS]                                                     | [NOTES]                                                  |
| :-----: | :------------ | :------------------------------------------------------------ | :------------------------------------------------------- |
|  [01]   | `node:sqlite` | `DatabaseSync`, `Database`, `Statement*`, `Session`, `backup` | Sync (`Database` aliases `DatabaseSync`); `backup` async |
|  [02]   | `node:vfs`    | `VirtualFileSystem`, `MemoryProvider`, `RealFSProvider`       | Includes `ZipProvider`, `ComposableProvider`             |
|  [03]   | `node:zlib`   | `ZipFile`, `ZipEntry`, `ZipBuffer`, `createZipArchive*`       | Includes `zipFiles`; `ZipFile` is disposable             |
|  [04]   | `node:zlib`   | `ZstdCompress`, `zstdCompress*`, `zstdDecompress*`, `crc32*`  | Streaming/one-shot Zstd and hardware CRC32C              |

## [02]-[CRYPTO_AND_NET]

One-shot functions cover digests, keys, and sockets:

| [INDEX] | [MODULE]            | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :------------------ | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `node:crypto`       | `hash`, `randomUUIDv7`, `argon2`, `argon2Sync`             | One-shot digest, UUIDv7, Argon2 KDF          |
|  [02]   | `node:crypto`       | `encapsulate`, `decapsulate`, `generateX509Certificate`    | Post-quantum ML-KEM, X.509, `parsePKCS12`    |
|  [03]   | `node:net/promises` | `connect`, `listen`, `BlockList`, `SocketAddress`, `isIP*` | Promise TCP/IPC sockets; `listen` takes `fd` |

## [03]-[FS_MODULE_UTIL]

Files, modules, and text utilities:

| [INDEX] | [MODULE]      | [EXPORTS]                                                       | [NOTES]                                       |
| :-----: | :------------ | :-------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `node:fs`     | `mkdtempDisposableSync`, `mkstemp*`, `glob*`, `openAsBlob`      | Disposable temp dirs, exclusive files, globs  |
|  [02]   | `node:module` | `registerHooks`, `findPackageJSON`, `stripTypeScriptTypes`      | Sync module hooks, manifest lookup, stripping |
|  [03]   | `node:module` | `enableCompileCache`, `flushCompileCache`, `getCompileCacheDir` | Persistent V8 bytecode cache across CLI runs  |
|  [04]   | `node:module` | `findSourceMap`, `SourceMap`, `setSourceMapsSupport`            | Runtime ECMA-426 source-map and scope lookup  |
|  [05]   | `node:util`   | `debounce`, `throttle`, `diff`, `getCallSites`, `parseEnv`      | Native rate shaping, diffs, frames, `.env`    |
|  [06]   | `node:util`   | `styleText`, `isPartialDeepStrictEqual`                         | Includes `convertProcessSignalToExitCode`     |

## [04]-[NATIVE_STREAMS_BENCH_WORKERS]

Native code, iterator streams, and benchmarks open behind a flag or a build:

| [INDEX] | [MODULE]           | [EXPORTS]                                                            | [GATE]                                       |
| :-----: | :----------------- | :------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `node:ffi`         | `DynamicLibrary`, `dlopen`, `dlsym`, `dlclose`, typed memory views   | Default on (`--allow-ffi` if `--permission`) |
|  [02]   | `node:stream/iter` | `Stream`, `Broadcast`, `Share`, `pull`, `push`, `pipeTo`, `text`     | `--experimental-stream-iter`                 |
|  [03]   | `node:stream/iter` | `bytes`, `from`, `fromReadable`, `toReadable`                        | `--experimental-stream-iter`                 |
|  [04]   | `node:bench`       | `bench`, `suite`, `describe`, `doNotOptimize`, `createRunner`        | `--experimental-bench`                       |
|  [05]   | `node:sea`         | `isSea`, `getAsset`, `getAssetAsBlob`, `getAssetKeys`, `getRawAsset` | Built via `--build-sea`                      |

Disposable handles (`DatabaseSync`, `ZipFile`, `mkdtempDisposableSync`, `DynamicLibrary`) enter a scope, and each throwing call becomes a typed failure:

```ts
import { DatabaseSync } from 'node:sqlite';
import { Effect, Schema, Struct } from 'effect';

class DatabaseError extends Schema.TaggedError<DatabaseError>()('DatabaseError', { cause: Schema.Defect() }) {}
const attempt = <A>(run: () => A) => Effect.try({ try: run, catch: (cause) => new DatabaseError({ cause }) });

const countDocuments = Effect.fnUntraced(
    function* (file: string) {
        const database = yield* Effect.acquireDisposable(attempt(() => new DatabaseSync(file, { readOnly: true })));
        return yield* attempt(() => database.prepare('SELECT count(*) AS total FROM document').get());
    },
    Effect.flatMap(Schema.decodeUnknownEffect(Schema.Struct({ total: Schema.Natural }))),
    Effect.map(Struct.get('total')),
    Effect.scoped,
);
```
