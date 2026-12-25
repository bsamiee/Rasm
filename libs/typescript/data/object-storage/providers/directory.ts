import { Array, Effect, FileSystem, Match, Option, Path, PlatformError, Predicate, Schema, Stream } from 'effect';
import { Mime } from 'effect/http';
import type { ObjectMetadata } from 'partial-content';
import { fsStore } from 'partial-content/fs';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const TEMPORARY = '.object-storage-tmp-';
const REFUSED_KEY = /[\0\\]|(?:^|\/)\.{0,2}(?:\/|$)/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify(
    { NotFound: 'NotFound', ObjectNotFoundError: 'NotFound', RangeError: 'RangeNotSatisfiable', BadResource: 'InvalidKey', ENAMETOOLONG: 'InvalidKey', AlreadyExists: 'PreconditionFailed', PermissionDenied: 'AccessDenied', EACCES: 'AccessDenied', EPERM: 'AccessDenied' },
    Match.type<unknown>().pipe(
        Match.when(PlatformError.isPlatformError, ({ reason }) => ({ code: reason._tag })),
        Match.when(Schema.is(Schema.Struct({ code: Schema.String })), ({ code }) => ({ code })),
        Match.when(Predicate.isError, ({ name }) => ({ code: name })),
        Match.orElse(() => ({})),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const DirectoryProvider = ObjectStorage.driver(
    Effect.fnUntraced(function* (config: { readonly root: string }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const root = path.resolve(config.root);
        const objects = fsStore({ root, reservedPrefix: '' });

        // --- [KEYS]

        const realPath = (target: string): Effect.Effect<string, PlatformError.PlatformError> =>
            Effect.catchReason(fs.realPath(target), 'PlatformError', 'NotFound', (_, error) => {
                const folder = path.dirname(target);
                return folder === target ? Effect.fail(error) : Effect.map(realPath(folder), (held) => path.join(held, path.basename(target)));
            });
        const resolve = (key: string) => (REFUSED_KEY.test(key) ? Option.none<string>() : path.resolveWithin(root, key)).pipe(Effect.fromOption(() => ({ _tag: 'InvalidKey' as const, key })));
        const locate = Effect.fnUntraced(function* (key: string) {
            const target = yield* resolve(key);
            const [base, held] = yield* Effect.mapError(Effect.all([realPath(root), realPath(target)]), fail);
            yield* path.resolveWithin(base, path.relative(base, held)).pipe(
                Option.filter((real) => real !== base),
                Effect.fromOption(() => ({ _tag: 'InvalidKey' as const, key })),
            );
            return target;
        });

        // --- [FILES]

        const read = <A>(key: string, run: (signal: AbortSignal) => Promise<A>) =>
            resolve(key).pipe(
                Effect.andThen(Effect.tryPromise({ try: run, catch: fail })),
                Effect.catchTag('NotFound', (failure) => Effect.andThen(locate(key), Effect.fail(failure))),
            );
        const describe = (key: string, size: number, { etag, lastModified }: Pick<ObjectMetadata, 'etag' | 'lastModified'>) => ({ key, size, contentType: Option.getOrUndefined(Mime.getType(key)), etag, lastModified });
        const head = (key: string) =>
            Effect.map(
                read(key, (signal) => objects.headObject(key, { signal })),
                (held) => describe(key, held.contentLength, held),
            );
        const write = Effect.fnUntraced(
            function* <E>(key: string, condition: Parameters<typeof ObjectInfo.rejectChanged>[1], fill: (temporary: string) => Effect.Effect<void, E | PlatformError.PlatformError>) {
                const target = yield* locate(key);
                const folder = path.dirname(target);
                yield* ObjectInfo.rejectChanged(head(key), condition);
                yield* fs.makeDirectory(folder, { recursive: true }).pipe(Effect.catchReason('PlatformError', 'AlreadyExists', () => Effect.void));
                const temporary = yield* fs.makeTempFileScoped({ directory: folder, prefix: TEMPORARY });
                yield* fill(temporary);
                yield* (condition.ifNoneMatch === '*' ? fs.link : fs.rename)(temporary, target);
                return yield* head(key);
            },
            Effect.scoped,
            Effect.catchTag('PlatformError', (error) => Effect.fail(fail(error))),
        );
        const walk = (prefix: string, folder: string): Effect.Effect<readonly string[], PlatformError.PlatformError> =>
            fs.readDirectoryEntries(path.join(root, folder)).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])),
                Effect.flatMap((entries) =>
                    Effect.forEach(
                        entries.filter(({ name }) => !name.startsWith(TEMPORARY)),
                        ({ name, type }) => {
                            const key = `${folder}${name}`;
                            const nested = `${key}/`;
                            return type === 'Directory' && (nested.startsWith(prefix) || prefix.startsWith(nested)) ? walk(prefix, nested) : Effect.succeed(type === 'File' ? [key] : []);
                        },
                    ),
                ),
                Effect.map(Array.flatten),
            );

        return {
            head,
            get: Effect.fnUntraced(function* (key, { range, ...condition }) {
                const { body, totalSize = 0, ...held } = yield* read(key, (signal) => objects.getObject(key, { signal, ...(range !== undefined && { range: { start: range.start, end: range.end } }) }));
                const info = describe(key, totalSize, held);
                const stream = body instanceof Uint8Array ? Stream.make(body) : Stream.fromReadableStream({ evaluate: () => body, onError: fail });
                yield* ObjectInfo.rejectChanged(Effect.succeed(info), condition).pipe(Effect.onError(() => stream.pipe(Stream.runHead, Effect.ignore)));
                return { info, range: held.range, stream };
            }),
            list: { keys: (prefix) => Effect.mapError(walk(prefix, ''), fail) },
            put: (key, stream, { condition }) => write(key, condition, (temporary) => Stream.run(stream, fs.sink(temporary))),
            copy: Effect.fnUntraced(function* (sourceKey, destinationKey, { condition }) {
                const [source] = yield* Effect.all([locate(sourceKey), head(sourceKey)]);
                yield* write(destinationKey, condition, (temporary) => fs.copyFile(source, temporary));
            }),
            delete: {
                limit: 1,
                run: ([key]) =>
                    Effect.flatMap(locate(key), (target) =>
                        fs.lstat(target).pipe(
                            Effect.flatMap(({ type }) => (type === 'Directory' ? Effect.void : fs.remove(target, { force: true }))),
                            Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
                            Effect.mapError(fail),
                        ),
                    ),
            },
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DirectoryProvider };
