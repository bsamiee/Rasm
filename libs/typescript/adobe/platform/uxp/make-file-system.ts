import type { Stats } from 'node:fs';
import type files from 'node:fs/promises';
import { Array, ByteSize, Clock, Effect, FileSystem, Option, Path, PlatformError, Predicate, Random, Record, Result, Schema, type Scope, Stream, Struct, SynchronizedRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REASONS = new Map<unknown, PlatformError.SystemErrorTag>(
    Record.collect({ AlreadyExists: [-17, -4075], BadResource: [-20, -21, -4052, -4068], Busy: [-16, -4082], DirectoryNotEmpty: [-66, -39, -4051], NotFound: [-2, -4058], PermissionDenied: [-1, -13, -4048, -4092] } as const, (tag, codes) => codes.map((code) => [code, tag] as const)).flat(),
);

// --- [TYPES] ---------------------------------------------------------------------------

interface HostFiles extends Pick<typeof files, 'copyFile' | 'mkdir' | 'readFile' | 'readdir' | 'rename' | 'rmdir' | 'unlink' | 'writeFile'> {
    readonly lstat: (path: string) => Promise<Pick<Stats, 'atime' | 'birthtime' | 'isDirectory' | 'mode' | 'mtime' | 'size'> & Partial<Pick<Stats, 'isSymbolicLink'>>>;
    readonly open: (path: string, flag: string, mode?: number) => Promise<number>;
    readonly close: (descriptor: number) => Promise<number>;
    readonly read: (descriptor: number, buffer: ArrayBufferLike, offset: number, length: number, position: number) => Promise<{ readonly bytesRead: number }>;
    readonly write: (descriptor: number, buffer: ArrayBufferLike, offset: number, length: number, position: number) => Promise<{ readonly bytesWritten: number }>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeHostFiles = Schema.decodeUnknownEffect(Schema.declare((module): module is HostFiles => Predicate.hasProperty(module, 'readFile') && Predicate.hasProperty(module, 'lstat')));

const isDirectory = (type: FileSystem.File.Type) => type === 'Directory';

const makeFileSystem = Effect.fnUntraced(function* (module: unknown) {
    const [host, { dirname, join, relative, resolveWithin }] = yield* Effect.all([decodeHostFiles(module), Path.Path]);
    const call = <A>(method: string, pathOrDescriptor: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => PlatformError.systemError({ _tag: REASONS.get(Predicate.hasProperty(cause, 'code') ? cause.code : cause) ?? 'Unknown', module: 'FileSystem', method, pathOrDescriptor, cause }) });
    const refuse = (method: string, description: string) => Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method, description }));
    const unsupported = (method: string) => () => refuse(method, 'UXP has no such file operation');

    // --- [FILES]

    const stat = (path: string) =>
        Effect.map(
            call('stat', path, () => host.lstat(path)),
            (info): FileSystem.File.Info => {
                const type = info.isSymbolicLink?.() === true ? 'SymbolicLink' : 'File';
                return {
                    ...Struct.Record(['ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()),
                    atime: Option.fromNullishOr(info.atime),
                    birthtime: Option.fromNullishOr(info.birthtime),
                    mtime: Option.fromNullishOr(info.mtime),
                    type: info.isDirectory() ? 'Directory' : type,
                    size: ByteSize.fromInputUnsafe(info.size),
                    mode: info.mode,
                    dev: 0n,
                };
            },
        );

    const open = Effect.fnUntraced(function* (path: string, { flag = 'r', mode, noFollow = false }: NonNullable<Parameters<FileSystem.FileSystem['open']>[1]> = {}): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
        yield* noFollow ? unsupported('open without following a link')() : Effect.void;
        const appends = flag.startsWith('a');
        const descriptor = yield* Effect.acquireRelease(
            call('open', path, () => host.open(path, flag, mode)),
            (opened) => Effect.orDie(call('close', path, () => host.close(opened))),
        );
        const cursor = SynchronizedRef.makeUnsafe(0n);
        const positionOf = (method: string, position: bigint) => (position < 0n ? refuse(method, 'position lies before the start of the file') : Effect.succeed(position));
        const advance = (transfer: (at: bigint) => Effect.Effect<number, PlatformError.PlatformError>) => SynchronizedRef.modifyEffect(cursor, (start) => Effect.map(transfer(start), (count) => [count, start + BigInt(count)] as const));
        const read: FileSystem.File['read'] = ({ buffer, byteLength, byteOffset }, { position } = {}) => {
            const from = (start: bigint) =>
                Effect.map(
                    call('read', path, () => host.read(descriptor, buffer, byteOffset, byteLength, Number(start))),
                    Struct.get('bytesRead'),
                );
            return position === undefined ? advance(from) : Effect.flatMap(positionOf('read', position), from);
        };
        const write: FileSystem.File['write'] = ({ buffer, byteLength, byteOffset }) => {
            const at = (start: bigint) =>
                Effect.map(
                    call('write', path, () => host.write(descriptor, buffer, byteOffset, byteLength, Number(start))),
                    Struct.get('bytesWritten'),
                );
            return appends ? at(-1n) : advance(at);
        };
        const writeAll: FileSystem.File['writeAll'] = (bytes) =>
            bytes.length === 0
                ? Effect.void
                : write(bytes).pipe(
                      Effect.filterOrFail(
                          (count) => count > 0,
                          () => PlatformError.systemError({ _tag: 'WriteZero', module: 'FileSystem', method: 'writeAll', pathOrDescriptor: path }),
                      ),
                      Effect.flatMap((count) => writeAll(bytes.subarray(count))),
                  );
        return {
            [FileSystem.FileTypeId]: FileSystem.FileTypeId,
            stat: stat(path),
            seek: (offset, from) => SynchronizedRef.updateAndGetEffect(cursor, (current) => positionOf('seek', offset + { start: 0n, current }[from])),
            sync: unsupported('sync')(),
            truncate: unsupported('truncate'),
            read,
            readAlloc: (size, options) =>
                Effect.suspend(() => {
                    const bytes = new Uint8Array(size);
                    return Effect.map(read(bytes, options), (count) => Option.liftPredicate(bytes.subarray(0, count), ({ length }) => length > 0));
                }),
            write,
            writeAll,
        };
    });

    const writeFile: FileSystem.FileSystem['writeFile'] = (path, data, options) => Effect.asVoid(call('writeFile', path, () => host.writeFile(path, data, { ...options })));
    const copyFile = (from: string, to: string) => Effect.asVoid(call('copyFile', from, () => host.copyFile(from, to)));

    // --- [DIRECTORIES]

    const typeOf = (path: string): Effect.Effect<Option.Option<FileSystem.File.Type>, PlatformError.PlatformError> =>
        stat(path).pipe(
            Effect.map(({ type }) => Option.some(type)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );

    const list = (path: string) => call('readDirectory', path, () => host.readdir(path));

    const readDirectoryEntries = (path: string) =>
        Effect.flatMap(list(path), (names) => Effect.filterMapEffect(names, (name) => Effect.map(typeOf(join(path, name)), (type) => Option.match(type, { onNone: () => Result.failVoid, onSome: (value) => Result.succeed({ name, type: value }) })), { concurrency: 'unbounded' }));

    const visitChildren = <A, Discard extends boolean>(path: string, visit: (child: string, type: FileSystem.File.Type, name: string) => Effect.Effect<A, PlatformError.PlatformError>, options: { readonly discard: Discard; readonly concurrency?: 'unbounded' }) =>
        Effect.flatMap(readDirectoryEntries(path), (entries) => Effect.forEach(entries, ({ name, type }) => visit(join(path, name), type, name), options));

    const readDirectory = (path: string, { recursive = false }: { readonly recursive?: boolean | undefined } = {}): Effect.Effect<string[], PlatformError.PlatformError> =>
        recursive ? visitChildren(path, (child, type, name) => (isDirectory(type) ? Effect.map(readDirectory(child, { recursive }), (nested) => [name, ...nested.map((entry) => join(name, entry))]) : Effect.succeed([name])), { discard: false, concurrency: 'unbounded' }).pipe(Effect.map(Array.flatten)) : list(path);

    const makeDirectory: FileSystem.FileSystem['makeDirectory'] = (path, options) => {
        const created = Effect.asVoid(call('makeDirectory', path, () => host.mkdir(path, { ...options })));
        const unlessFolder = Effect.catchReason(created, 'PlatformError', 'AlreadyExists', (_, error) => Effect.flatMap(typeOf(path), (type) => (Option.contains(type, 'Directory') ? Effect.void : Effect.fail(error))));
        return options?.recursive === true ? unlessFolder : created;
    };

    const ignoreNotFound = (removal: Effect.Effect<void, PlatformError.PlatformError>) => Effect.catchReason(removal, 'PlatformError', 'NotFound', () => Effect.void);

    const removeEntry = (path: string, type: FileSystem.File.Type, recursive: boolean): Effect.Effect<void, PlatformError.PlatformError> => {
        const removeEntries = visitChildren(path, (child, childType) => ignoreNotFound(removeEntry(child, childType, true)), { discard: true, concurrency: 'unbounded' });
        const removeOwn = Effect.asVoid(call('remove', path, () => (isDirectory(type) ? host.rmdir(path) : host.unlink(path))));
        return recursive && isDirectory(type) ? Effect.andThen(removeEntries, removeOwn) : removeOwn;
    };

    const remove: FileSystem.FileSystem['remove'] = (path, { recursive = false, force = false } = {}) => {
        const removal = Effect.flatMap(stat(path), ({ type }) => removeEntry(path, type, recursive));
        return force ? ignoreNotFound(removal) : removal;
    };

    const copyEntry = (from: string, to: string, type: FileSystem.File.Type, overwrite: boolean): Effect.Effect<void, PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const targetType = yield* typeOf(to);
            const copyEntries = visitChildren(from, (child, childType, name) => copyEntry(child, join(to, name), childType, overwrite), { discard: true });
            const copyContent = overwrite || Option.isNone(targetType) ? copyFile(from, to) : Effect.void;
            yield* Option.exists(targetType, (existingType) => isDirectory(existingType) !== isDirectory(type)) ? PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: to }) : Effect.void;
            yield* isDirectory(type) ? Effect.andThen(makeDirectory(to, { recursive: true }), copyEntries) : copyContent;
        });

    const copy: FileSystem.FileSystem['copy'] = Effect.fnUntraced(function* (from, to, { overwrite = false, preserveTimestamps = false } = {}) {
        yield* preserveTimestamps ? unsupported('copy with timestamps')() : Effect.void;
        const { type } = yield* stat(from);
        yield* Option.isSome(resolveWithin(from, relative(from, to))) ? refuse('copy', `cannot copy ${from} into itself`) : Effect.void;
        yield* makeDirectory(dirname(to), { recursive: true });
        yield* copyEntry(from, to, type, overwrite);
    });

    // --- [TEMPORARY_ENTRIES]

    const makeTempPath = ({ directory = 'plugin-temp:/', prefix = '', suffix = '' }: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined } = {}) =>
        Effect.zipWith(Clock.currentTimeMillis, Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER), (now, salt) => join(directory, `${prefix}${now}-${salt}${suffix}`));

    const makeTempDirectory: FileSystem.FileSystem['makeTempDirectory'] = (options) => Effect.tap(makeTempPath(options), (path) => makeDirectory(path));
    const makeTempFile: FileSystem.FileSystem['makeTempFile'] = (options) => Effect.tap(makeTempPath(options), (path) => writeFile(path, new Uint8Array(), { flag: 'wx' }));
    const removeOnClose = (create: Effect.Effect<string, PlatformError.PlatformError>) => Effect.acquireRelease(create, (path) => Effect.orDie(remove(path, { recursive: true, force: true })));

    // --- [SERVICE]

    return FileSystem.make({
        access: (path, { readable = false, writable = false } = {}) => (readable || writable ? unsupported('access of a mode')() : Effect.asVoid(stat(path))),
        copy,
        copyFile,
        lstat: stat,
        stat,
        open,
        readFile: (path) =>
            Effect.map(
                call('readFile', path, () => host.readFile(path)),
                (bytes) => new Uint8Array(bytes),
            ),
        writeFile,
        readDirectory,
        readDirectoryEntries,
        makeDirectory,
        rename: (from, to) => Effect.asVoid(call('rename', from, () => host.rename(from, to))),
        remove,
        makeTempDirectory,
        makeTempDirectoryScoped: (options) => removeOnClose(makeTempDirectory(options)),
        makeTempFile,
        makeTempFileScoped: (options) => removeOnClose(makeTempFile(options)),
        ...Record.map(Struct.Record(['chmod', 'chown', 'link', 'readLink', 'realPath', 'symlink', 'truncate', 'utimes'], unsupported), (refusal, method) => refusal(method)),
        watch: () => Stream.unwrap(unsupported('watch')()),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeFileSystem };
