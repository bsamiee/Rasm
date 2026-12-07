import { createReadStream } from 'node:fs';
import { constants, copyFile, mkdir, readdir, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { Array, ByteSize, Config, DateTime, Effect, Option, Path, Predicate, Result, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Mime } from 'effect/http';
import { fsStore } from 'partial-content/fs';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface DirectoryConfig {
    readonly root: string;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;
type ListEntry = Stream.Success<ReturnType<Backend['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEMP_FILE = /^\.object-storage-tmp-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const errnoCode = (cause: unknown): string | undefined => (Error.isError(cause) && Predicate.hasProperty(cause, 'code') && Predicate.isString(cause.code) ? cause.code : undefined);
const fail = StorageError.classify({ ENOENT: 'NotFound', ENOTDIR: 'NotFound', ELOOP: 'NotFound', EISDIR: 'InvalidKey', ERR_FS_EISDIR: 'InvalidKey', ENAMETOOLONG: 'InvalidKey', EEXIST: 'PreconditionFailed', EACCES: 'AccessDenied', EPERM: 'AccessDenied' }, (cause) => ({ code: errnoCode(cause) }));
const statFile = (target: string, key: string, operation: StorageError['operation']): ReturnType<Backend['head']> =>
    Effect.tryPromise({ try: () => stat(target, { bigint: true }), catch: fail(operation, key) }).pipe(
        Effect.map((stats) =>
            Option.liftPredicate(stats, (entry) => entry.isFile()).pipe(
                Option.map((file) => ({
                    key,
                    size: ByteSize.bytes(file.size),
                    contentType: Option.getOrUndefined(Mime.getType(key)),
                    etag: `W/"${file.size.toString(16)}-${file.mtimeNs.toString(16)}"`,
                    lastModified: Option.getOrUndefined(DateTime.make(Number(file.mtimeMs))),
                })),
            ),
        ),
        Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
    );
const makeBackend = (path: Path.Path, { root }: DirectoryConfig) => {
    const resolvedRoot = path.resolve(root);
    const ancestorsOf = (target: string) => Array.unfold(target, (current) => (current === resolvedRoot || path.dirname(current) === current ? Option.none() : Option.some([current, path.dirname(current)] as const)));
    const resolveKey = Effect.fnUntraced(function* (key: string, operation: StorageError['operation']) {
        const invalid = StorageError.of({ _tag: 'InvalidKey' }, operation, key);
        yield* Effect.when(invalid(), Effect.succeed(key.includes('\0') || key.includes('\\') || !key.split('/').every((segment) => segment.length > 0 && segment !== '.' && segment !== '..')));
        const target = yield* path.resolveWithin(resolvedRoot, key).pipe(
            Option.filter((candidate) => candidate !== resolvedRoot),
            Effect.fromOption(invalid),
        );
        const base = yield* Effect.tryPromise({ try: () => realpath(resolvedRoot), catch: fail(operation, key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => Effect.succeed(resolvedRoot)));
        const found = yield* Effect.findFirstFilter(ancestorsOf(target), (candidate) =>
            Effect.tryPromise({ try: () => realpath(candidate), catch: fail(operation, key) }).pipe(
                Effect.map((real) => Result.succeed({ candidate, real })),
                Effect.catchReason('StorageError', 'NotFound', () => Effect.succeed(Result.failVoid)),
            ),
        );
        yield* Effect.when(invalid(), Effect.succeed(found.pipe(Option.exists(({ candidate, real }) => !path.resolveWithin(base, path.relative(base, real)).pipe(Option.exists((resolved) => candidate !== target || resolved !== base))))));
        return target;
    });
    const ensureParent = (target: string, key: string, operation: StorageError['operation']) =>
        Effect.tryPromise({
            try: () => mkdir(path.dirname(target), { recursive: true }),
            catch: (cause) => {
                const code = errnoCode(cause);
                return code === 'EEXIST' || code === 'ENOTDIR' ? StorageError.of({ _tag: 'InvalidKey' }, operation, key)(cause) : fail(operation, key)(cause);
            },
        });
    const writeAtomic = (target: string, failure: (cause: unknown) => StorageError, write: (temporary: string, signal: AbortSignal) => Promise<void>) => {
        const temporary = path.join(path.dirname(target), `.object-storage-tmp-${SecureRandom.uuidV7Unsafe()}`);
        return Effect.tryPromise({ try: (signal) => write(temporary, signal), catch: failure }).pipe(
            Effect.andThen(Effect.tryPromise({ try: () => rename(temporary, target), catch: failure })),
            Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => rm(temporary, { force: true }), catch: failure }))),
        );
    };
    return {
        objects: fsStore({ root: resolvedRoot, reservedPrefix: '' }),
        head: (key) => resolveKey(key, 'head').pipe(Effect.flatMap((target) => statFile(target, key, 'head'))),
        get: Effect.fnUntraced(function* (key, options) {
            const target = yield* resolveKey(key, 'get');
            const found = yield* statFile(target, key, 'get').pipe(Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'NotFound' }, 'get', key))));
            const { info, range } = yield* ObjectStorage.resolveRead(key, found, options);
            return { info, stream: Stream.suspend(() => Stream.fromAsyncIterable<Uint8Array, StorageError>(createReadStream(target, Option.getOrUndefined(range)), fail('get', key))) };
        }),
        put: Effect.fnUntraced(function* (key, bytes, options) {
            const target = yield* resolveKey(key, 'put');
            yield* Effect.when(StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)(), statFile(target, key, 'put').pipe(Effect.map((current) => ObjectStorage.preconditionFails(current, options))));
            yield* ensureParent(target, key, 'put');
            yield* options.ifNoneMatch === '*' ? Effect.tryPromise({ try: (signal) => writeFile(target, bytes, { flag: 'wx', signal }), catch: fail('put', key) }) : writeAtomic(target, fail('put', key), (temporary, signal) => writeFile(temporary, bytes, { signal }));
            return yield* statFile(target, key, 'put').pipe(Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'Unavailable' }, 'put', key))));
        }),
        delete: (key) =>
            resolveKey(key, 'delete').pipe(
                Effect.flatMap((target) => Effect.tryPromise({ try: () => rm(target, { force: true }), catch: fail('delete', key) })),
                Effect.catchIf(
                    (error) => error.reason._tag === 'NotFound' || errnoCode(error.cause) === 'EISDIR' || errnoCode(error.cause) === 'ERR_FS_EISDIR',
                    () => Effect.void,
                ),
            ),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options) {
            const [source, destination] = yield* Effect.all([resolveKey(sourceKey, 'copy'), resolveKey(destinationKey, 'copy')]);
            yield* statFile(source, sourceKey, 'copy').pipe(Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'NotFound' }, 'copy', sourceKey))));
            yield* ensureParent(destination, destinationKey, 'copy');
            yield* options.ifNoneMatch === '*' ? Effect.tryPromise({ try: () => copyFile(source, destination, constants.COPYFILE_EXCL), catch: fail('copy', destinationKey) }) : writeAtomic(destination, fail('copy', destinationKey), (temporary) => copyFile(source, temporary));
            return yield* statFile(destination, destinationKey, 'copy').pipe(Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'Unavailable' }, 'copy', destinationKey))));
        }),
        list: (options) =>
            Stream.unwrap(
                Effect.tryPromise({ try: () => readdir(resolvedRoot, { recursive: true, withFileTypes: true }), catch: fail('list', options.prefix) }).pipe(
                    Effect.catchReason('StorageError', 'NotFound', () => Effect.succeed([])),
                    Effect.map((dirents) => {
                        const symlinks = new Set(dirents.filter((entry) => entry.isSymbolicLink()).map((entry) => path.join(entry.parentPath, entry.name)));
                        const keys = dirents.flatMap((entry) => (!entry.isFile() || TEMP_FILE.test(entry.name) || (symlinks.size > 0 && !symlinks.isDisjointFrom(new Set(ancestorsOf(entry.parentPath)))) ? [] : [{ key: path.relative(resolvedRoot, path.join(entry.parentPath, entry.name)).split(path.sep).join('/') }]));
                        return Stream.fromIterable(ObjectStorage.groupEntries(keys, options));
                    }),
                ),
            ).pipe(
                Stream.filterMapEffect((entry) =>
                    entry._tag === 'Prefix'
                        ? Effect.succeed(Result.succeed<ListEntry>(entry))
                        : statFile(path.resolve(resolvedRoot, entry.info.key), entry.info.key, 'list').pipe(Effect.map(Option.match({ onNone: () => Result.failVoid, onSome: (info): Result.Result<ListEntry, void> => Result.succeed({ _tag: 'Object', info }) }))),
                ),
            ),
    } satisfies Backend;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Directory = {
    layer: (config: DirectoryConfig) => ObjectStorage.layer(Effect.map(Path.Path, (path) => makeBackend(path, config))),
    layerConfig: (config: Config.Wrap<DirectoryConfig>) => ObjectStorage.layer(Effect.zipWith(Path.Path, Config.unwrap(config), makeBackend)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Directory };
