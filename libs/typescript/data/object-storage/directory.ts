import { randomBytes } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { constants, copyFile, mkdir, readdir, rename, rm, stat, writeFile } from 'node:fs/promises';
import { dirname, posix, relative, resolve, sep } from 'node:path';
import { ByteSize, Config, DateTime, Effect, Function, Option, Order, Stream } from 'effect';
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
type SelectedEntry = { readonly kind: 'object'; readonly key: string } | { readonly kind: 'prefix'; readonly prefix: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorCode = (cause: unknown): string | undefined => (Error.isError(cause) && 'code' in cause && typeof cause.code === 'string' ? cause.code : undefined);
const fsError =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const code = errorCode(cause);
        if (code === 'ENOENT' || code === 'ENOTDIR') {
            return StorageError.of({ reason: { _tag: 'NotFound' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (code === 'EEXIST') {
            return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (code === 'EACCES' || code === 'EPERM') {
            return StorageError.of({ reason: { _tag: 'AccessDenied' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        return StorageError.of({ reason: { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
    };
const resolveKey = (root: string, key: string, operation: typeof StorageError.Operation.Type): Effect.Effect<string, StorageError> => {
    if (key.length === 0 || key.includes('\0') || key.includes('\\') || key.startsWith('/')) {
        return StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key });
    }
    const target = resolve(root, key);
    if (!target.startsWith(`${root}${sep}`)) {
        return StorageError.of({ reason: { _tag: 'InvalidKey' }, operation, key });
    }
    return Effect.succeed(target);
};
const statInfo = (key: string, stats: { readonly size: bigint; readonly mtimeNs: bigint; readonly mtimeMs: bigint }): ObjectInfo => {
    const contentType = Option.getOrUndefined(Mime.getType(key));
    return {
        key,
        size: ByteSize.bytes(stats.size),
        ...(contentType === undefined ? {} : { contentType }),
        etag: `W/"${stats.size.toString(16)}-${stats.mtimeNs.toString(16)}"`,
        lastModified: DateTime.makeUnsafe(Number(stats.mtimeMs)),
    };
};
const walkFiles = (root: string, dir: string): Effect.Effect<readonly string[], StorageError> =>
    Effect.tryPromise({ try: () => readdir(dir, { withFileTypes: true }), catch: fsError('list') }).pipe(
        Effect.catchIf(({ reason }) => reason._tag === 'NotFound', Function.constant(Effect.succeed([]))),
        Effect.flatMap((entries) =>
            Effect.forEach(entries, (entry) => {
                const full = resolve(dir, entry.name);
                if (entry.isDirectory()) {
                    return walkFiles(root, full);
                }
                if (entry.isFile()) {
                    return Effect.succeed([relative(root, full).split(sep).join(posix.sep)]);
                }
                return Effect.succeed<readonly string[]>([]);
            }),
        ),
        Effect.map((nested) => nested.flat().toSorted(Order.String)),
    );
const makeBackend = ({ root }: DirectoryConfig): Effect.Effect<Backend> => {
    const resolvedRoot = resolve(root);
    const head: Backend['head'] = (key) =>
        resolveKey(resolvedRoot, key, 'head').pipe(
            Effect.flatMap((target) => Effect.tryPromise({ try: () => stat(target, { bigint: true }), catch: fsError('head', key) })),
            Effect.map((stats) => (stats.isFile() ? Option.some(statInfo(key, stats)) : Option.none<ObjectInfo>())),
            Effect.catchIf(({ reason }) => reason._tag === 'NotFound', Function.constant(Effect.succeedNone)),
        );
    const deleteOne: Backend['delete'] = (key) =>
        resolveKey(resolvedRoot, key, 'delete').pipe(Effect.flatMap((target) => Effect.tryPromise({ try: () => rm(target, { force: true }), catch: fsError('delete', key) })));
    const backend: Backend = {
        objects: fsStore({ root: resolvedRoot, reservedPrefix: '' }),
        head,
        get: (key, options = {}) =>
            resolveKey(resolvedRoot, key, 'get').pipe(
                Effect.flatMap((target) =>
                    Effect.tryPromise({ try: () => stat(target, { bigint: true }), catch: fsError('get', key) }).pipe(
                        Effect.flatMap((stats) => {
                            if (!stats.isFile()) {
                                return StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key });
                            }
                            const info = statInfo(key, stats);
                            if (options.ifMatch !== undefined && info.etag !== options.ifMatch) {
                                return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
                            }
                            const streamOptions = options.range === undefined ? undefined : { start: options.range.start, ...(options.range.end === undefined ? {} : { end: options.range.end }) };
                            const stream = Stream.fromAsyncIterable<Uint8Array, StorageError>(createReadStream(target, streamOptions), fsError('get', key));
                            return Effect.succeed(ObjectStorage.read(info, stream));
                        }),
                    ),
                ),
            ),
        put: Effect.fnUntraced(function* (key, body, options = {}) {
            const target = yield* resolveKey(resolvedRoot, key, 'put');
            if (options.ifMatch !== undefined) {
                const current = yield* head(key);
                if (!Option.exists(current, ({ etag }) => etag === options.ifMatch)) {
                    return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
                }
            }
            const bytes = yield* ObjectStorage.toBytes(body);
            yield* Effect.tryPromise({ try: () => mkdir(dirname(target), { recursive: true }), catch: fsError('put', key) });
            if (options.ifNoneMatch === '*') {
                yield* Effect.tryPromise({ try: () => writeFile(target, bytes, { flag: 'wx' }), catch: fsError('put', key) });
            } else {
                const temporary = `${target}.${randomBytes(8).toString('hex')}.tmp`;
                yield* Effect.tryPromise({ try: () => writeFile(temporary, bytes), catch: fsError('put', key) }).pipe(
                    Effect.andThen(Effect.tryPromise({ try: () => rename(temporary, target), catch: fsError('put', key) })),
                    Effect.tapError(() => Effect.ignore(Effect.tryPromise({ try: () => rm(temporary, { force: true }), catch: fsError('put', key) }))),
                );
            }
            const stats = yield* Effect.tryPromise({ try: () => stat(target, { bigint: true }), catch: fsError('put', key) });
            return statInfo(key, stats);
        }),
        delete: deleteOne,
        deleteMany: (keys) => Effect.forEach(keys, deleteOne, { concurrency: 8, discard: true }),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
            const [source, destination] = yield* Effect.all([resolveKey(resolvedRoot, sourceKey, 'copy'), resolveKey(resolvedRoot, destinationKey, 'copy')]);
            yield* Effect.tryPromise({ try: () => mkdir(dirname(destination), { recursive: true }), catch: fsError('copy', destinationKey) });
            yield* Effect.tryPromise({
                try: () => copyFile(source, destination, options.ifNoneMatch === '*' ? constants.COPYFILE_EXCL : 0),
                catch: fsError('copy', destinationKey),
            });
            const stats = yield* Effect.tryPromise({ try: () => stat(destination, { bigint: true }), catch: fsError('copy', destinationKey) });
            return statInfo(destinationKey, stats);
        }),
        list: (options = {}) => {
            const prefix = options.prefix ?? '';
            const { delimiter } = options;
            return Stream.unwrap(
                walkFiles(resolvedRoot, resolvedRoot).pipe(
                    Effect.flatMap((allKeys) => {
                        const matching = prefix.length === 0 ? allKeys : allKeys.filter((key) => key.startsWith(prefix));
                        const seenPrefixes = new Set<string>();
                        const selected = matching.flatMap((key): readonly SelectedEntry[] => {
                            if (delimiter === undefined) {
                                return [{ kind: 'object', key }];
                            }
                            const cut = key.indexOf(delimiter, prefix.length);
                            if (cut === -1) {
                                return [{ kind: 'object', key }];
                            }
                            const group = key.slice(0, cut + delimiter.length);
                            if (seenPrefixes.has(group)) {
                                return [];
                            }
                            seenPrefixes.add(group);
                            return [{ kind: 'prefix', prefix: group }];
                        });
                        const bounded = options.limit === undefined ? selected : selected.slice(0, options.limit);
                        return Effect.forEach(bounded, (entry): Effect.Effect<Option.Option<ListEntry>, StorageError> => {
                            if (entry.kind === 'prefix') {
                                return Effect.succeedSome({ _tag: 'Prefix', prefix: entry.prefix });
                            }
                            return head(entry.key).pipe(Effect.map(Option.map((info) => ({ _tag: 'Object' as const, info }))));
                        });
                    }),
                    Effect.map((items) => Stream.fromIterable(items.flatMap(Option.toArray))),
                ),
            );
        },
    };
    return Effect.succeed(backend);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Directory = {
    layer: (config: DirectoryConfig) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<DirectoryConfig>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Directory };
