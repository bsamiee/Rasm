import { Array, ByteSize, DateTime, Effect, FileSystem, Function, Match, Option, Path, PlatformError, Predicate, Result, Stream, Struct } from 'effect';
import { Mime } from 'effect/http';
import { fsStore, ObjectNotFoundError } from 'partial-content/fs';
import { ObjectStorageError } from '#/errors';
import { Provider } from '#/providers/provider';
import { ObjectStorage } from '#/storage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEMPORARY = '.object-storage-tmp-';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify({ NotFound: 'NotFound', BadResource: 'InvalidKey', AlreadyExists: 'PreconditionFailed', PermissionDenied: 'AccessDenied' }, (cause) => ({
    code: PlatformError.isPlatformError(cause) ? cause.reason._tag : undefined,
    status: cause instanceof ObjectNotFoundError ? cause.status : undefined,
}));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Directory = Provider.layers(
    Effect.fnUntraced(function* ({ root }: { readonly root: string }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const resolvedRoot = path.resolve(root);
        const objects = fsStore({ root: resolvedRoot, reservedPrefix: '' });
        const resolveKey = Effect.fnUntraced(
            function* (key: string, operation: ObjectStorageError['operation']) {
                const invalid = ObjectStorageError.of({ _tag: 'InvalidKey' }, operation, key);
                yield* Effect.when(invalid(), Effect.succeed(key.includes('\0') || key.includes('\\') || !key.split('/').every((segment) => segment.length > 0 && segment !== '.' && segment !== '..')));
                const target = yield* path.resolveWithin(resolvedRoot, key).pipe(
                    Option.filter((candidate) => candidate !== resolvedRoot),
                    Effect.fromOption(invalid),
                );
                const base = yield* fs.realPath(resolvedRoot).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(resolvedRoot)));
                const found = yield* Effect.findFirstFilter(
                    Array.unfold(target, (current) => (current === resolvedRoot || path.dirname(current) === current ? Option.none() : Option.some([current, path.dirname(current)] as const))),
                    (candidate) =>
                        fs.realPath(candidate).pipe(
                            Effect.map((real) => Result.succeed({ candidate, real })),
                            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                        ),
                );
                yield* Effect.when(invalid(), Effect.succeed(found.pipe(Option.exists(({ candidate, real }) => !path.resolveWithin(base, path.relative(base, real)).pipe(Option.exists((resolved) => candidate !== target || resolved !== base))))));
                return target;
            },
            (effect, key, operation) => Effect.catchTag(effect, 'PlatformError', fail(operation, key)),
        );
        const describe = (key: string, operation: ObjectStorageError['operation']) =>
            Effect.tryPromise({ try: (signal) => objects.headObject(key, { signal }), catch: fail(operation, key) }).pipe(
                Effect.map(({ contentLength, etag, lastModified }) => Option.some({ key, size: ByteSize.bytes(contentLength), contentType: Option.getOrUndefined(Mime.getType(key)), etag, lastModified: Option.fromUndefinedOr(lastModified).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined) })),
                Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.succeedNone),
            );
        const store = Effect.fnUntraced(function* (target: string, { ifNoneMatch }: { readonly ifNoneMatch?: '*' | undefined }, fill: (temporary: string) => Effect.Effect<void, PlatformError.PlatformError | ObjectStorageError>) {
            const folder = path.dirname(target);
            yield* fs.makeDirectory(folder, { recursive: true }).pipe(Effect.catchReason('PlatformError', 'AlreadyExists', () => Effect.void));
            const temporary = yield* fs.makeTempFileScoped({ directory: folder, prefix: TEMPORARY });
            yield* fill(temporary);
            yield* (ifNoneMatch === '*' ? fs.link : fs.rename)(temporary, target);
        }, Effect.scoped);
        const walk = (folder: readonly string[]): Effect.Effect<readonly { readonly key: string }[], PlatformError.PlatformError> =>
            fs.readDirectoryEntries(path.join(resolvedRoot, ...folder)).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<FileSystem.DirectoryEntry>())),
                Effect.map(Array.filter(({ name }) => !name.startsWith(TEMPORARY))),
                Effect.flatMap(
                    Effect.forEach(({ name, type }) =>
                        Match.value(type).pipe(
                            Match.when('Directory', () => walk([...folder, name])),
                            Match.when('File', () => Effect.succeed([{ key: [...folder, name].join('/') }])),
                            Match.orElse(() => Effect.succeed([])),
                        ),
                    ),
                ),
                Effect.map(Array.flatten),
            );
        return yield* ObjectStorage.make({
            objects,
            head: (key) => resolveKey(key, 'head').pipe(Effect.andThen(describe(key, 'head'))),
            get: Effect.fnUntraced(function* (key, options) {
                const target = yield* resolveKey(key, 'get');
                const found = yield* describe(key, 'get').pipe(Effect.flatMap(Effect.fromOption(ObjectStorageError.of({ _tag: 'NotFound' }, 'get', key))));
                const { info, range } = yield* Provider.resolveRead(found, options);
                return { info, stream: fs.stream(target, { offset: range.pipe(Option.map(Struct.get('start')), Option.getOrUndefined), bytesToRead: range.pipe(Option.as(info.size), Option.getOrUndefined) }).pipe(Stream.mapError(fail('get', key))) };
            }),
            put: Effect.fnUntraced(function* (key, stream, options) {
                const target = yield* resolveKey(key, 'put');
                yield* Effect.when(ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)(), describe(key, 'put').pipe(Effect.map((current) => Provider.preconditionFails(current, options))));
                yield* store(target, options, (temporary) => Stream.run(stream, fs.sink(temporary))).pipe(Effect.catchTag('PlatformError', fail('put', key)));
                return yield* describe(key, 'put').pipe(Effect.flatMap(Effect.fromOption(ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', key))));
            }),
            delete: Effect.fnUntraced(function* (key) {
                const target = yield* resolveKey(key, 'delete');
                yield* Effect.when(
                    fs.remove(target, { force: true }),
                    fs.lstat(target).pipe(
                        Effect.map(({ type }) => type !== 'Directory'),
                        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                    ),
                ).pipe(Effect.mapError(fail('delete', key)));
            }),
            copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options) {
                const [source, destination] = yield* Effect.all([resolveKey(sourceKey, 'copy'), resolveKey(destinationKey, 'copy')]);
                yield* describe(sourceKey, 'copy').pipe(Effect.flatMap(Effect.fromOption(ObjectStorageError.of({ _tag: 'NotFound' }, 'copy', sourceKey))));
                yield* store(destination, options, (temporary) => fs.copyFile(source, temporary)).pipe(Effect.catchTag('PlatformError', fail('copy', destinationKey)));
            }),
            list: (options) =>
                walk([]).pipe(
                    Effect.mapBoth({ onSuccess: (keys) => Stream.fromIterable(Provider.groupEntries(keys, options)), onFailure: fail('list', options.prefix) }),
                    Stream.unwrap,
                    Stream.filterMapEffect((entry) =>
                        Effect.succeed(entry).pipe(
                            Effect.filterOrElse(Predicate.isString, (file) => Effect.flatMap(describe(file.key, 'list'), Effect.fromOption)),
                            Effect.catchNoSuchElement,
                            Effect.map(Result.fromOption(Function.constVoid)),
                        ),
                    ),
                ),
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Directory };
