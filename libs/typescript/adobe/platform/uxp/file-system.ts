import type { Stats } from 'node:fs';
import type files from 'node:fs/promises';
import { Array, ByteSize, Clock, Effect, FileSystem, Option, Path, PlatformError, Predicate, Random, Record, Ref, Schema, type Scope, Stream, Struct } from 'effect';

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

const makeFileSystem = Effect.fnUntraced(function* (module: unknown) {
    const [host, path] = yield* Effect.all([decodeHostFiles(module), Path.Path]);
    const call = <A>(method: string, pathOrDescriptor: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => PlatformError.systemError({ _tag: REASONS.get(Predicate.hasProperty(cause, 'code') ? cause.code : cause) ?? 'Unknown', module: 'FileSystem', method, pathOrDescriptor, cause }) });
    const refuse = (method: string, description: string) => Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method, description }));
    const lacking = (method: string) => () => refuse(method, 'UXP has no such file operation');

    // --- [FILES]

    const stat = (at: string) =>
        Effect.map(
            call('stat', at, () => host.lstat(at)),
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
    const open = Effect.fnUntraced(function* (at: string, { flag = 'r', mode, noFollow = false }: NonNullable<Parameters<FileSystem.FileSystem['open']>[1]> = {}): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
        yield* noFollow ? lacking('open without following a link')() : Effect.void;
        const appends = flag.startsWith('a');
        const descriptor = yield* Effect.acquireRelease(
            call('open', at, () => host.open(at, flag, mode)),
            (held) => Effect.orDie(call('close', at, () => host.close(held))),
        );
        const cursor = yield* Ref.make(0n);
        const inFile = (method: string, position: bigint) => (position < 0n ? refuse(method, 'position lies before the start of the file') : Effect.succeed(position));
        const read: FileSystem.File['read'] = Effect.fnUntraced(function* ({ buffer, byteLength, byteOffset }, { position } = {}) {
            const start = yield* inFile('read', position ?? (yield* Ref.get(cursor)));
            const { bytesRead } = yield* call('read', at, () => host.read(descriptor, buffer, byteOffset, byteLength, Number(start)));
            yield* position === undefined ? Ref.set(cursor, start + BigInt(bytesRead)) : Effect.void;
            return bytesRead;
        });
        const write: FileSystem.File['write'] = Effect.fnUntraced(function* ({ buffer, byteLength, byteOffset }) {
            const start = yield* Ref.get(cursor);
            const { bytesWritten } = yield* call('write', at, () => host.write(descriptor, buffer, byteOffset, byteLength, appends ? -1 : Number(start)));
            yield* appends ? Effect.void : Ref.set(cursor, start + BigInt(bytesWritten));
            return bytesWritten;
        });
        const writeAll: FileSystem.File['writeAll'] = Effect.fnUntraced(function* (bytes) {
            const written =
                bytes.length === 0
                    ? 0
                    : yield* Effect.filterOrFail(
                          write(bytes),
                          (count) => count > 0,
                          () => PlatformError.systemError({ _tag: 'WriteZero', module: 'FileSystem', method: 'writeAll', pathOrDescriptor: at }),
                      );
            yield* written < bytes.length ? writeAll(bytes.subarray(written)) : Effect.void;
        });
        return {
            [FileSystem.FileTypeId]: FileSystem.FileTypeId,
            stat: stat(at),
            seek: (offset, from) =>
                Ref.get(cursor).pipe(
                    Effect.flatMap((held) => inFile('seek', from === 'start' ? offset : held + offset)),
                    Effect.tap((position) => Ref.set(cursor, position)),
                ),
            sync: lacking('sync')(),
            truncate: lacking('truncate'),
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

    const writeFile: FileSystem.FileSystem['writeFile'] = (at, data, options) => Effect.asVoid(call('writeFile', at, () => host.writeFile(at, data, { ...options })));
    const copyFile = (from: string, to: string) => Effect.asVoid(call('copyFile', from, () => host.copyFile(from, to)));

    // --- [FOLDERS]

    const typeOf = (at: string): Effect.Effect<Option.Option<FileSystem.File.Type>, PlatformError.PlatformError> =>
        stat(at).pipe(
            Effect.map(({ type }) => Option.some(type)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
    const list = (at: string) => call('readDirectory', at, () => host.readdir(at));
    const readDirectoryEntries = (at: string) =>
        Effect.flatMap(
            list(at),
            Effect.forEach(
                (name) =>
                    Effect.map(
                        typeOf(path.join(at, name)),
                        Option.map((type) => ({ name, type })),
                    ),
                { concurrency: 'unbounded' },
            ),
        ).pipe(Effect.map(Array.getSomes));
    const readDirectory = (at: string, { recursive = false }: { readonly recursive?: boolean | undefined } = {}): Effect.Effect<string[], PlatformError.PlatformError> =>
        recursive
            ? Effect.flatMap(
                  readDirectoryEntries(at),
                  Effect.forEach(({ name, type }) => (type === 'Directory' ? Effect.map(readDirectory(path.join(at, name), { recursive }), (inner) => [name, ...inner.map((each) => path.join(name, each))]) : Effect.succeed([name])), { concurrency: 'unbounded' }),
              ).pipe(Effect.map(Array.flatten))
            : list(at);
    const makeDirectory: FileSystem.FileSystem['makeDirectory'] = (at, options) => Effect.asVoid(call('makeDirectory', at, () => host.mkdir(at, { ...options })));
    const unlessGone = (removed: Effect.Effect<void, PlatformError.PlatformError>) => Effect.catchReason(removed, 'PlatformError', 'NotFound', () => Effect.void);
    const clear = (at: string, type: FileSystem.File.Type, recursive: boolean): Effect.Effect<void, PlatformError.PlatformError> => {
        const inside = Effect.flatMap(
            readDirectoryEntries(at),
            Effect.forEach((entry) => unlessGone(clear(path.join(at, entry.name), entry.type, true)), { concurrency: 'unbounded', discard: true }),
        );
        const removed = Effect.asVoid(call('remove', at, () => (type === 'Directory' ? host.rmdir(at) : host.unlink(at))));
        return recursive && type === 'Directory' ? Effect.andThen(inside, removed) : removed;
    };
    const remove: FileSystem.FileSystem['remove'] = (at, { recursive = false, force = false } = {}) => {
        const removed = Effect.flatMap(stat(at), ({ type }) => clear(at, type, recursive));
        return force ? unlessGone(removed) : removed;
    };
    const place = (from: string, to: string, type: FileSystem.File.Type, overwrite: boolean): Effect.Effect<void, PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const there = yield* typeOf(to);
            const inside = Effect.flatMap(
                readDirectoryEntries(from),
                Effect.forEach((entry) => place(path.join(from, entry.name), path.join(to, entry.name), entry.type, overwrite), { discard: true }),
            );
            const written = overwrite || Option.isNone(there) ? copyFile(from, to) : Effect.void;
            yield* Option.exists(there, (held) => (held === 'Directory') !== (type === 'Directory')) ? PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: to }) : Effect.void;
            yield* type === 'Directory' ? Effect.andThen(makeDirectory(to, { recursive: true }), inside) : written;
        });
    const copy: FileSystem.FileSystem['copy'] = Effect.fnUntraced(function* (from, to, { overwrite = false, preserveTimestamps = false } = {}) {
        yield* preserveTimestamps ? lacking('copy with timestamps')() : Effect.void;
        const { type } = yield* stat(from);
        yield* Option.isSome(path.resolveWithin(from, path.relative(from, to))) ? refuse('copy', `cannot copy ${from} into itself`) : Effect.void;
        yield* makeDirectory(path.dirname(to), { recursive: true });
        yield* place(from, to, type, overwrite);
    });

    // --- [TEMPORARY]

    const named = ({ directory = 'plugin-temp:/', prefix = '', suffix = '' }: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined } = {}) =>
        Effect.zipWith(Clock.currentTimeMillis, Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER), (now, salt) => path.join(directory, `${prefix}${now}-${salt}${suffix}`));
    const makeTempDirectory: FileSystem.FileSystem['makeTempDirectory'] = (options) => Effect.tap(named(options), (at) => makeDirectory(at));
    const makeTempFile: FileSystem.FileSystem['makeTempFile'] = (options) => Effect.tap(named(options), (at) => writeFile(at, new Uint8Array(), { flag: 'wx' }));
    const kept = (made: Effect.Effect<string, PlatformError.PlatformError>) => Effect.acquireRelease(made, (at) => Effect.orDie(remove(at, { recursive: true, force: true })));

    return FileSystem.make({
        access: (at, { readable = false, writable = false } = {}) => (readable || writable ? lacking('access of a mode')() : Effect.asVoid(stat(at))),
        copy,
        copyFile,
        lstat: stat,
        stat,
        open,
        readFile: (at) =>
            Effect.map(
                call('readFile', at, () => host.readFile(at)),
                (held) => new Uint8Array(held),
            ),
        writeFile,
        readDirectory,
        readDirectoryEntries,
        makeDirectory,
        rename: (from, to) => Effect.asVoid(call('rename', from, () => host.rename(from, to))),
        remove,
        makeTempDirectory,
        makeTempDirectoryScoped: (options) => kept(makeTempDirectory(options)),
        makeTempFile,
        makeTempFileScoped: (options) => kept(makeTempFile(options)),
        chmod: lacking('chmod'),
        chown: lacking('chown'),
        link: lacking('link'),
        readLink: lacking('readLink'),
        realPath: lacking('realPath'),
        symlink: lacking('symlink'),
        truncate: lacking('truncate'),
        utimes: lacking('utimes'),
        watch: () => Stream.unwrap(lacking('watch')()),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeFileSystem };
