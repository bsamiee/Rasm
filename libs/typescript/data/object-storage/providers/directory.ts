import { createReadStream } from 'node:fs';
import { constants, copyFile, mkdir, readdir, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { basename, dirname, extname, format, isAbsolute, join, normalize, parse, posix, relative, resolve, sep, toNamespacedPath } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Array, ByteSize, Config, DateTime, Effect, Function, Option, Path, PlatformError, Predicate, type Record, Result, Stream } from 'effect';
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

const hostPath = Path.make({
    sep,
    basename,
    dirname,
    extname,
    format,
    isAbsolute,
    join,
    normalize,
    parse,
    relative,
    resolve,
    toNamespacedPath,
    fromFileUrl: (url) => Effect.try({ try: () => fileURLToPath(url), catch: (cause) => new PlatformError.BadArgument({ module: 'Path', method: 'fromFileUrl', cause }) }),
    toFileUrl: (path) => Effect.try({ try: () => pathToFileURL(path), catch: (cause) => new PlatformError.BadArgument({ module: 'Path', method: 'toFileUrl', cause }) }),
});

const TEMP_FILE = /^\.object-storage-tmp-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const FS_REASON: Record.ReadonlyRecord<string, StorageError['reason']> = {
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

const errnoCode = (cause: unknown): string | undefined => (Error.isError(cause) && Predicate.hasProperty(cause, 'code') && Predicate.isString(cause.code) ? cause.code : undefined);
const fsError =
    (operation: StorageError['operation'], key?: string) =>
    (cause: unknown): StorageError => {
        const code = errnoCode(cause);
        return StorageError.of({ reason: (code === undefined ? undefined : FS_REASON[code]) ?? { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
    };
const isWithin = (base: string, candidate: string, allowEqual: boolean): boolean => hostPath.resolveWithin(base, hostPath.relative(base, candidate)).pipe(Option.exists((resolved) => allowEqual || resolved !== base));
const ancestorsOf = (root: string, target: string) => Array.unfold(target, (current) => (current === root || hostPath.dirname(current) === current ? Option.none() : Option.some([current, hostPath.dirname(current)] as const)));
const verifySymlinkContainment = Effect.fnUntraced(function* (root: string, target: string, base: string, key: string, operation: StorageError['operation']) {
    const found = yield* Effect.findFirstFilter(ancestorsOf(root, target), (candidate) =>
        Effect.tryPromise({ try: () => realpath(candidate), catch: fsError(operation, key) }).pipe(
            Effect.map((real) => Result.succeed({ candidate, real })),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeed(Result.failVoid)),
        ),
    );
    return yield* Effect.succeed(target).pipe(
        Effect.filterOrFail(
            () => !Option.exists(found, ({ candidate, real }) => !isWithin(base, real, candidate !== target)),
            () => StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key }),
        ),
    );
});
const resolveKey = Effect.fnUntraced(function* (root: string, key: string, operation: StorageError['operation']) {
    const validKey = !key.includes('\0') && !key.includes('\\') && key.split('/').every((segment) => segment.length > 0 && segment !== '.' && segment !== '..');
    yield* validKey ? Effect.void : StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key });
    const target = yield* hostPath.resolveWithin(root, key).pipe(
        Option.filter((candidate) => candidate !== root),
        Effect.fromOption(() => StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key })),
    );
    const base = yield* Effect.tryPromise({ try: () => realpath(root), catch: fsError(operation, key) }).pipe(
        Effect.asSome,
        Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
    );
    return yield* Option.match(base, {
        onNone: () => Effect.succeed(target),
        onSome: (realBase) => verifySymlinkContainment(root, target, realBase, key, operation),
    });
});
const statFile = (target: string, key: string, operation: StorageError['operation']): Effect.Effect<Option.Option<ObjectInfo>, StorageError> =>
    Effect.tryPromise({ try: () => stat(target, { bigint: true }), catch: fsError(operation, key) }).pipe(
        Effect.map((stats) =>
            Option.liftPredicate(stats, (entry) => entry.isFile()).pipe(
                Option.map((file) => {
                    const lastModified = Option.getOrUndefined(DateTime.make(Number(file.mtimeMs)));
                    return {
                        key,
                        size: ByteSize.bytes(file.size),
                        ...Option.match(Mime.getType(key), { onNone: () => ({}), onSome: (contentType) => ({ contentType }) }),
                        etag: `W/"${file.size.toString(16)}-${file.mtimeNs.toString(16)}"`,
                        ...(lastModified === undefined ? {} : { lastModified }),
                    };
                }),
            ),
        ),
        Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
    );
const ensureParent = (target: string, key: string, operation: StorageError['operation']) =>
    Effect.tryPromise({
        try: () => mkdir(hostPath.dirname(target), { recursive: true }),
        catch: (cause) => {
            const code = errnoCode(cause);
            return code === 'EEXIST' || code === 'ENOTDIR' ? StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key, cause }) : fsError(operation, key)(cause);
        },
    });
const writeAtomic = (target: string, key: string, operation: StorageError['operation'], write: (temporary: string, signal: AbortSignal) => Promise<void>) => {
    const temporary = hostPath.join(hostPath.dirname(target), `.object-storage-tmp-${SecureRandom.uuidV7Unsafe()}`);
    return Effect.tryPromise({ try: (signal) => write(temporary, signal), catch: fsError(operation, key) }).pipe(
        Effect.andThen(Effect.tryPromise({ try: () => rename(temporary, target), catch: fsError(operation, key) })),
        Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => rm(temporary, { force: true }), catch: () => undefined }))),
    );
};
const readFileRange = (target: string, key: string, info: ObjectInfo, range: { readonly start: number; readonly end?: number }) =>
    ObjectStorage.clampRange(key, range, info.size).pipe(
        Effect.map(({ start, end, length }) =>
            ObjectStorage.read(
                { ...info, size: ByteSize.bytes(length) },
                Stream.suspend(() => Stream.fromAsyncIterable<Uint8Array, StorageError>(createReadStream(target, { start, end }), fsError('get', key))),
            ),
        ),
    );
const assertIfMatch = (target: string, key: string, expectedEtag: string) =>
    statFile(target, key, 'put').pipe(
        Effect.filterOrFail(
            (current) => Option.exists(current, ({ etag }) => expectedEtag === '*' || etag === expectedEtag),
            () => StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key }),
        ),
        Effect.asVoid,
    );
const makeBackend = ({ root }: DirectoryConfig): Effect.Effect<Backend> =>
    Effect.sync(() => {
        const resolvedRoot = hostPath.resolve(root);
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
                yield* options.ifMatch !== undefined && options.ifMatch !== '*' && info.etag !== options.ifMatch ? StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key }) : Effect.void;
                return yield* Option.fromUndefinedOr(options.range).pipe(
                    Option.match({
                        onNone: () =>
                            Effect.succeed(
                                ObjectStorage.read(
                                    info,
                                    Stream.suspend(() => Stream.fromAsyncIterable<Uint8Array, StorageError>(createReadStream(target), fsError('get', key))),
                                ),
                            ),
                        onSome: (range) => readFileRange(target, key, info, range),
                    }),
                );
            }),
            put: Effect.fnUntraced(function* (key, body, options = {}) {
                const target = yield* resolveKey(resolvedRoot, key, 'put');
                yield* options.ifMatch === undefined ? Effect.void : assertIfMatch(target, key, options.ifMatch);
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
                            const symlinks = new Set(dirents.filter((entry) => entry.isSymbolicLink()).map((entry) => hostPath.join(entry.parentPath, entry.name)));
                            const keys = dirents.flatMap((entry) =>
                                !entry.isFile() || TEMP_FILE.test(entry.name) || (symlinks.size > 0 && !symlinks.isDisjointFrom(new Set(ancestorsOf(resolvedRoot, entry.parentPath)))) ? [] : [hostPath.relative(resolvedRoot, hostPath.join(entry.parentPath, entry.name)).split(hostPath.sep).join(posix.sep)],
                            );
                            return Stream.fromIterable(ObjectStorage.groupEntries(keys, Function.identity, options));
                        }),
                    ),
                ).pipe(
                    Stream.filterMapEffect((entry) =>
                        entry._tag === 'Prefix'
                            ? Effect.succeed(Result.succeed<ListEntry>(entry))
                            : statFile(hostPath.resolve(resolvedRoot, entry.item), entry.item, 'list').pipe(Effect.map(Option.match({ onNone: () => Result.failVoid, onSome: (info: ObjectInfo): Result.Result<ListEntry, void> => Result.succeed({ _tag: 'Object', info }) }))),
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
