import { createReadStream } from 'node:fs';
import { constants, copyFile, mkdir, readdir, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { dirname, join, posix, relative, resolve, sep } from 'node:path';
import { Array, ByteSize, Config, DateTime, Effect, Function, Option, Result, Stream } from 'effect';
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
type ObjectInfo = Option.Option.Value<Effect.Success<ReturnType<ObjectStorage['Service']['head']>>>;
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEMP_FILE = /^\.object-storage-tmp-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const FS_REASON: Readonly<Record<string, typeof StorageError.Reason.Type>> = {
    ENOENT: { _tag: 'NotFound' },
    ENOTDIR: { _tag: 'NotFound' },
    ELOOP: { _tag: 'NotFound' },
    EISDIR: { _tag: 'InvalidKey' },
    ERR_FS_EISDIR: { _tag: 'InvalidKey' },
    ENAMETOOLONG: { _tag: 'InvalidKey' },
    EEXIST: { _tag: 'PreconditionFailed' },
    EACCES: { _tag: 'AccessDenied' },
    EPERM: { _tag: 'AccessDenied' },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const errnoCode = (cause: unknown): string | undefined => (Error.isError(cause) && 'code' in cause && typeof cause.code === 'string' ? cause.code : undefined);
const fsError =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const code = errnoCode(cause);
        return StorageError.of({ reason: (code === undefined ? undefined : FS_REASON[code]) ?? { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
    };
const isInside = (base: string, candidate: string, allowEqual: boolean): boolean => (candidate === base ? allowEqual : candidate.startsWith(base.endsWith(sep) ? base : `${base}${sep}`));
const ancestorsOf = (root: string, target: string) => Array.unfold(target, (current) => (current === root || dirname(current) === current ? Option.none() : Option.some([current, dirname(current)] as const)));
const resolveKey = Effect.fnUntraced(function* (root: string, key: string, operation: typeof StorageError.Operation.Type) {
    if (key.includes('\0') || key.includes('\\') || key.split('/').some((segment) => segment.length === 0 || segment === '.' || segment === '..')) {
        return yield* StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key });
    }
    const target = resolve(root, key);
    if (!isInside(root, target, false)) {
        return yield* StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key });
    }
    const base = yield* Effect.tryPromise({ try: () => realpath(root), catch: fsError(operation, key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => Effect.undefined));
    if (base === undefined) {
        return target;
    }
    const found = yield* Effect.findFirstFilter(ancestorsOf(root, target), (candidate) =>
        Effect.tryPromise({ try: () => realpath(candidate), catch: fsError(operation, key) }).pipe(
            Effect.map((real) => Result.succeed({ candidate, real })),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeed(Result.failVoid)),
        ),
    );
    if (Option.exists(found, ({ candidate, real }) => !isInside(base, real, candidate !== target))) {
        return yield* StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key });
    }
    return target;
});
const statFile = (target: string, key: string, operation: typeof StorageError.Operation.Type): Effect.Effect<Option.Option<ObjectInfo>, StorageError> =>
    Effect.tryPromise({ try: () => stat(target, { bigint: true }), catch: fsError(operation, key) }).pipe(
        Effect.map((stats) => {
            if (!stats.isFile()) {
                return Option.none<ObjectInfo>();
            }
            const lastModified = Option.getOrUndefined(DateTime.make(Number(stats.mtimeMs)));
            return Option.some({
                key,
                size: ByteSize.bytes(stats.size),
                ...Option.match(Mime.getType(key), { onNone: () => ({}), onSome: (contentType) => ({ contentType }) }),
                etag: `W/"${stats.size.toString(16)}-${stats.mtimeNs.toString(16)}"`,
                ...(lastModified === undefined ? {} : { lastModified }),
            });
        }),
        Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
    );
const ensureParent = (target: string, key: string, operation: typeof StorageError.Operation.Type) =>
    Effect.tryPromise({
        try: () => mkdir(dirname(target), { recursive: true }),
        catch: (cause) => {
            const code = errnoCode(cause);
            return code === 'EEXIST' || code === 'ENOTDIR' ? StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key, cause }) : fsError(operation, key)(cause);
        },
    });
const writeAtomic = (target: string, key: string, operation: typeof StorageError.Operation.Type, write: (temporary: string, signal: AbortSignal) => Promise<void>) => {
    const temporary = join(dirname(target), `.object-storage-tmp-${SecureRandom.uuidV7Unsafe()}`);
    return Effect.tryPromise({ try: (signal) => write(temporary, signal), catch: fsError(operation, key) }).pipe(
        Effect.andThen(Effect.tryPromise({ try: () => rename(temporary, target), catch: fsError(operation, key) })),
        Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => rm(temporary, { force: true }), catch: () => undefined }))),
    );
};
const makeBackend = ({ root }: DirectoryConfig): Effect.Effect<Backend> =>
    Effect.sync(() => {
        const resolvedRoot = resolve(root);
        const deleteOne: Backend['delete'] = (key) =>
            resolveKey(resolvedRoot, key, 'delete').pipe(
                Effect.flatMap((target) =>
                    Effect.tryPromise({ try: () => rm(target, { force: true }), catch: fsError('delete', key) }).pipe(
                        Effect.catchIf(
                            (error) => error.reason._tag === 'NotFound' || errnoCode(error.cause) === 'EISDIR' || errnoCode(error.cause) === 'ERR_FS_EISDIR',
                            () => Effect.void,
                        ),
                    ),
                ),
            );
        const backend: Backend = {
            objects: fsStore({ root: resolvedRoot, reservedPrefix: '' }),
            head: (key) => resolveKey(resolvedRoot, key, 'head').pipe(Effect.flatMap((target) => statFile(target, key, 'head'))),
            get: Effect.fnUntraced(function* (key, options = {}) {
                const target = yield* resolveKey(resolvedRoot, key, 'get');
                const info = yield* statFile(target, key, 'get').pipe(Effect.flatMap(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key }))));
                if (options.ifMatch !== undefined && options.ifMatch !== '*' && info.etag !== options.ifMatch) {
                    return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
                }
                if (options.range === undefined) {
                    return ObjectStorage.read(
                        info,
                        Stream.suspend(() => Stream.fromAsyncIterable<Uint8Array, StorageError>(createReadStream(target), fsError('get', key))),
                    );
                }
                const { start, end, length } = yield* ObjectStorage.clampRange(key, options.range, info.size);
                return ObjectStorage.read(
                    { ...info, size: ByteSize.bytes(length) },
                    Stream.suspend(() => Stream.fromAsyncIterable<Uint8Array, StorageError>(createReadStream(target, { start, end }), fsError('get', key))),
                );
            }),
            put: Effect.fnUntraced(function* (key, body, options = {}) {
                const target = yield* resolveKey(resolvedRoot, key, 'put');
                if (options.ifMatch !== undefined) {
                    const current = yield* statFile(target, key, 'put');
                    if (!Option.exists(current, ({ etag }) => options.ifMatch === '*' || etag === options.ifMatch)) {
                        return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
                    }
                }
                const bytes = yield* ObjectStorage.toBytes(body);
                yield* ensureParent(target, key, 'put');
                yield* options.ifNoneMatch === '*' ? Effect.tryPromise({ try: (signal) => writeFile(target, bytes, { flag: 'wx', signal }), catch: fsError('put', key) }) : writeAtomic(target, key, 'put', (temporary, signal) => writeFile(temporary, bytes, { signal }));
                return yield* statFile(target, key, 'put').pipe(Effect.flatMap(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'put', key }))));
            }),
            delete: deleteOne,
            deleteMany: (keys) => Effect.forEach(keys, deleteOne, { concurrency: 8, discard: true }),
            copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
                const [source, destination] = yield* Effect.all([resolveKey(resolvedRoot, sourceKey, 'copy'), resolveKey(resolvedRoot, destinationKey, 'copy')]);
                yield* statFile(source, sourceKey, 'copy').pipe(Effect.flatMap(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'copy', key: sourceKey }))));
                yield* ensureParent(destination, destinationKey, 'copy');
                yield* options.ifNoneMatch === '*' ? Effect.tryPromise({ try: () => copyFile(source, destination, constants.COPYFILE_EXCL), catch: fsError('copy', destinationKey) }) : writeAtomic(destination, destinationKey, 'copy', (temporary) => copyFile(source, temporary));
                return yield* statFile(destination, destinationKey, 'copy').pipe(Effect.flatMap(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'copy', key: destinationKey }))));
            }),
            list: (options = {}) =>
                Stream.unwrap(
                    Effect.tryPromise({ try: () => readdir(resolvedRoot, { recursive: true, withFileTypes: true }), catch: fsError('list', options.prefix) }).pipe(
                        Effect.catchReason('StorageError', 'NotFound', () => Effect.succeed([])),
                        Effect.map((dirents) => {
                            const symlinks = new Set(dirents.filter((entry) => entry.isSymbolicLink()).map((entry) => join(entry.parentPath, entry.name)));
                            const keys = dirents.flatMap((entry) => (!entry.isFile() || TEMP_FILE.test(entry.name) || (symlinks.size > 0 && !symlinks.isDisjointFrom(new Set(ancestorsOf(resolvedRoot, entry.parentPath)))) ? [] : [relative(resolvedRoot, join(entry.parentPath, entry.name)).split(sep).join(posix.sep)]));
                            return Stream.fromIterable(ObjectStorage.groupEntries(keys, Function.identity, options));
                        }),
                    ),
                ).pipe(
                    Stream.filterMapEffect((entry) =>
                        entry._tag === 'Prefix'
                            ? Effect.succeed(Result.succeed<ListEntry>(entry))
                            : statFile(resolve(resolvedRoot, entry.item), entry.item, 'list').pipe(Effect.map(Option.match({ onNone: () => Result.failVoid, onSome: (info: ObjectInfo): Result.Result<ListEntry, void> => Result.succeed({ _tag: 'Object', info }) }))),
                    ),
                ),
        };
        return backend;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Directory = {
    layer: (config: DirectoryConfig) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<DirectoryConfig>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Directory };
