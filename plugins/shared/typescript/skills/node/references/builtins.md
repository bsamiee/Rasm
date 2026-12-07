# [NODE_BUILTINS]

Built-in `node:*` modules covering embedded databases, virtual filesystems, compression, cryptography, networking, diagnostics, and native bindings.

## [01]-[DATA_AND_STORAGE]

| [INDEX] | [MODULE]      | [EXPORTS]                                                     | [NOTES]                                                  |
| :-----: | :------------ | :------------------------------------------------------------ | :------------------------------------------------------- |
|  [01]   | `node:sqlite` | `DatabaseSync`, `Database`, `Statement*`, `Session`, `backup` | Sync (`Database` aliases `DatabaseSync`); `backup` async |
|  [02]   | `node:vfs`    | `VirtualFileSystem`, `MemoryProvider`, `RealFSProvider`       | Includes `ZipProvider`, `ComposableProvider`             |
|  [03]   | `node:zlib`   | `ZipFile`, `ZipEntry`, `ZipBuffer`, `createZipArchive*`       | Includes `zipFiles`; `ZipFile` is disposable             |
|  [04]   | `node:zlib`   | `ZstdCompress`, `zstdCompress*`, `zstdDecompress*`, `crc32*`  | Streaming/one-shot Zstd and hardware CRC32C              |

## [02]-[CRYPTO_AND_NET]

| [INDEX] | [MODULE]            | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :------------------ | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `node:crypto`       | `hash`, `randomUUIDv7`, `argon2`, `argon2Sync`             | One-shot digest, UUIDv7, Argon2 KDF          |
|  [02]   | `node:crypto`       | `encapsulate`, `decapsulate`, `generateX509Certificate`    | Post-quantum ML-KEM, X.509, `parsePKCS12`    |
|  [03]   | `node:net/promises` | `connect`, `listen`, `BlockList`, `SocketAddress`, `isIP*` | Promise TCP/IPC sockets; `listen` takes `fd` |

## [03]-[FS_MODULE_UTIL]

| [INDEX] | [MODULE]      | [EXPORTS]                                                       | [NOTES]                                       |
| :-----: | :------------ | :-------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `node:fs`     | `mkdtempDisposableSync`, `mkstemp*`, `glob*`, `openAsBlob`      | Disposable temp dirs, exclusive files, globs  |
|  [02]   | `node:module` | `registerHooks`, `findPackageJSON`, `stripTypeScriptTypes`      | Sync module hooks, manifest lookup, stripping |
|  [03]   | `node:module` | `enableCompileCache`, `flushCompileCache`, `getCompileCacheDir` | Persistent V8 bytecode cache across CLI runs  |
|  [04]   | `node:module` | `findSourceMap`, `SourceMap`, `setSourceMapsSupport`            | Runtime ECMA-426 source-map and scope lookup  |
|  [05]   | `node:util`   | `debounce`, `throttle`, `diff`, `getCallSites`, `parseEnv`      | Native rate shaping, diffs, frames, `.env`    |
|  [06]   | `node:util`   | `styleText`, `isPartialDeepStrictEqual`                         | Includes `convertProcessSignalToExitCode`     |

## [04]-[NATIVE_STREAMS_BENCH_WORKERS]

| [INDEX] | [MODULE]           | [EXPORTS]                                                            | [GATE]                                       |
| :-----: | :----------------- | :------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `node:ffi`         | `DynamicLibrary`, `dlopen`, `dlsym`, `dlclose`, typed memory views   | Default on (`--allow-ffi` if `--permission`) |
|  [02]   | `node:stream/iter` | `Stream`, `Broadcast`, `Share`, `pull`, `push`, `pipeTo`, `text`     | `--experimental-stream-iter`                 |
|  [03]   | `node:stream/iter` | `bytes`, `from`, `fromReadable`, `toReadable`                        | `--experimental-stream-iter`                 |
|  [04]   | `node:bench`       | `bench`, `suite`, `describe`, `doNotOptimize`, `createRunner`        | `--experimental-bench`                       |
|  [05]   | `node:sea`         | `isSea`, `getAsset`, `getAssetAsBlob`, `getAssetKeys`, `getRawAsset` | Built via `--build-sea`                      |

- Acquire disposable handles (`DatabaseSync`, `ZipFile`, `mkdtempDisposableSync`, `DynamicLibrary`) via `Effect.acquireDisposable` in `Effect.scoped`
- Wrap sync calls (`node:sqlite` `exec`, `prepare`, `get`) via `Effect.try`, and async calls (`backup`, `node:net/promises`) via `Effect.tryPromise`
- Wrap raw `node:worker_threads` `Worker` and `node:child_process.fork` handles in `Effect.acquireRelease` when `effect/workers` does not fit

```ts
import { Effect, Schema } from 'effect';
import { mkdtempDisposableSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';

class DatabaseError extends Schema.TaggedError<DatabaseError, { readonly brand: unique symbol }>('DatabaseError')('DatabaseError', {
    operation: Schema.String,
    cause: Schema.Defect(),
}) {}

const countDocuments = Effect.fnUntraced(function* () {
    const directory = yield* Effect.acquireDisposable(Effect.sync(() => mkdtempDisposableSync(join(tmpdir(), 'doc-'))));
    const database = yield* Effect.acquireDisposable(Effect.sync(() => new DatabaseSync(join(directory.path, 'index.db'))));
    yield* Effect.try({
        try: () => database.exec('CREATE TABLE docs (id TEXT PRIMARY KEY)'),
        catch: (cause) => new DatabaseError({ operation: 'exec', cause }),
    });
    const statement = yield* Effect.try({
        try: () => database.prepare('SELECT count(*) AS total FROM docs'),
        catch: (cause) => new DatabaseError({ operation: 'prepare', cause }),
    });
    return yield* Effect.try({
        try: () => statement.get(),
        catch: (cause) => new DatabaseError({ operation: 'get', cause }),
    });
}, Effect.scoped);

export { countDocuments };
```
