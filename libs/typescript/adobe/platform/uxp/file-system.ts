import type files from 'node:fs/promises';
import { Array, ByteSize, Clock, Effect, FileSystem, Option, type Path, PlatformError, Predicate, Random, Record, Ref, Schema, type Scope, Stream, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REASONS = new Map<unknown, PlatformError.SystemErrorTag>(Record.collect({ NotFound: [-2, -4058], AlreadyExists: [-17, -4075], PermissionDenied: [-1, -13, -4048, -4092], Busy: [-16, -4082], DirectoryNotEmpty: [-66, -39, -4051] } as const, (tag, codes) => codes.map((code) => [code, tag] as const)).flat());

// --- [TYPES] ---------------------------------------------------------------------------

interface HostFiles extends Pick<typeof files, 'copyFile' | 'lstat' | 'mkdir' | 'readFile' | 'readdir' | 'rename' | 'rmdir' | 'unlink' | 'writeFile'> {
    readonly open: (path: string, flag: string, mode?: number) => Promise<number>;
    readonly close: (descriptor: number) => Promise<number>;
    readonly read: (descriptor: number, buffer: ArrayBuffer, offset: number, length: number, position: number) => Promise<{ readonly bytesRead: number }>;
    readonly write: (descriptor: number, buffer: ArrayBuffer, offset: number, length: number, position: number) => Promise<{ readonly bytesWritten: number }>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const UxpFileSystem = {
    Module: Schema.declare((module): module is HostFiles => Predicate.hasProperty(module, 'readFile') && Predicate.hasProperty(module, 'lstat')),
    make: (host: HostFiles, path: Path.Path): FileSystem.FileSystem => {
        const call = <A>(method: string, pathOrDescriptor: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => PlatformError.systemError({ _tag: REASONS.get(Predicate.hasProperty(cause, 'code') ? cause.code : cause) ?? 'Unknown', module: 'FileSystem', method, pathOrDescriptor, cause }) });
        const absent = (method: string) => () => Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method, description: 'UXP has no such file operation' }));

        // --- [FILES]

        const stat = (at: string) =>
            Effect.map(
                call('stat', at, () => host.lstat(at)),
                (held): FileSystem.File.Info => ({
                    ...Struct.Record(['ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()),
                    mtime: Option.fromNullishOr(held.mtime),
                    atime: Option.fromNullishOr(held.atime),
                    birthtime: Option.fromNullishOr(held.birthtime),
                    type: held.isDirectory() ? 'Directory' : 'File',
                    size: ByteSize.fromInputUnsafe(held.size),
                    mode: held.mode,
                    dev: 0n,
                }),
            );
        const open = Effect.fnUntraced(function* (at: string, { flag = 'r', mode }: NonNullable<Parameters<FileSystem.FileSystem['open']>[1]> = {}): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
            const descriptor = yield* Effect.acquireRelease(
                call('open', at, () => host.open(at, flag, mode)),
                (held) => Effect.orDie(call('close', at, () => host.close(held))),
            );
            const cursor = yield* Ref.make(0n);
            const read: FileSystem.File['read'] = Effect.fnUntraced(function* (buffer, { position } = {}) {
                const start = position ?? (yield* Ref.get(cursor));
                const chunk = new ArrayBuffer(buffer.length);
                const { bytesRead } = yield* call('read', at, () => host.read(descriptor, chunk, 0, chunk.byteLength, Number(start)));
                buffer.set(new Uint8Array(chunk, 0, bytesRead));
                yield* position === undefined ? Ref.set(cursor, start + BigInt(bytesRead)) : Effect.void;
                return bytesRead;
            });
            const write: FileSystem.File['write'] = Effect.fnUntraced(function* (bytes) {
                const start = yield* Ref.get(cursor);
                const { bytesWritten } = yield* call('write', at, () => host.write(descriptor, new Uint8Array(bytes).buffer, 0, bytes.length, flag.startsWith('a') ? -1 : Number(start)));
                yield* Ref.set(cursor, start + BigInt(bytesWritten));
                return bytesWritten;
            });
            const writeAll: FileSystem.File['writeAll'] = (bytes) => Effect.flatMap(write(bytes), (written) => (written < bytes.length ? writeAll(bytes.subarray(written)) : Effect.void));
            return {
                [FileSystem.FileTypeId]: FileSystem.FileTypeId,
                stat: stat(at),
                seek: (offset, from) => Ref.updateAndGet(cursor, (held) => (from === 'start' ? offset : held + offset)),
                sync: absent('sync')(),
                truncate: absent('truncate'),
                read,
                readAlloc: (size, options) =>
                    Effect.suspend(() => {
                        const buffer = new Uint8Array(size);
                        return Effect.map(read(buffer, options), (count) => Option.liftPredicate(buffer.subarray(0, count), ({ length }) => length > 0));
                    }),
                write,
                writeAll,
            };
        });
        const writeFile: FileSystem.FileSystem['writeFile'] = (at, data, options) => Effect.asVoid(call('writeFile', at, () => host.writeFile(at, data, { ...options })));

        // --- [FOLDERS]

        const readDirectoryEntries: FileSystem.FileSystem['readDirectoryEntries'] = (at) =>
            Effect.flatMap(
                call('readDirectory', at, () => host.readdir(at)),
                Effect.forEach((name) => Effect.map(stat(path.join(at, name)), ({ type }) => ({ name, type })), { concurrency: 'unbounded' }),
            );
        const readDirectory = (at: string, { recursive = false }: { readonly recursive?: boolean | undefined } = {}): Effect.Effect<string[], PlatformError.PlatformError> =>
            recursive
                ? Effect.flatMap(
                      readDirectoryEntries(at),
                      Effect.forEach(({ name, type }) => (type === 'Directory' ? Effect.map(readDirectory(path.join(at, name), { recursive }), (inner) => [name, ...inner.map((each) => path.join(name, each))]) : Effect.succeed([name])), { concurrency: 'unbounded' }),
                  ).pipe(Effect.map(Array.flatten))
                : call('readDirectory', at, () => host.readdir(at));
        const makeDirectory: FileSystem.FileSystem['makeDirectory'] = (at, options) => Effect.asVoid(call('makeDirectory', at, () => host.mkdir(at, { ...options })));
        const remove = (at: string, { recursive = false, force = false }: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined } = {}): Effect.Effect<void, PlatformError.PlatformError> => {
            const emptied = recursive
                ? Effect.flatMap(
                      readDirectory(at),
                      Effect.forEach((name) => remove(path.join(at, name), { recursive }), { discard: true }),
                  )
                : Effect.void;
            const removed = Effect.flatMap(stat(at), ({ type }) =>
                type === 'Directory'
                    ? Effect.andThen(
                          emptied,
                          call('remove', at, () => host.rmdir(at)),
                      )
                    : call('remove', at, () => host.unlink(at)),
            ).pipe(Effect.asVoid);
            return force ? Effect.catchReason(removed, 'PlatformError', 'NotFound', () => Effect.void) : removed;
        };

        // --- [TEMPORARY]

        const named = ({ directory = 'plugin-temp:/', prefix = '', suffix = '' }: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined } = {}) =>
            Effect.zipWith(Clock.currentTimeMillis, Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER), (now, salt) => path.join(directory, `${prefix}${now}-${salt}${suffix}`));
        const makeTempDirectory: FileSystem.FileSystem['makeTempDirectory'] = (options) => Effect.tap(named(options), (at) => makeDirectory(at));
        const makeTempFile: FileSystem.FileSystem['makeTempFile'] = (options) => Effect.tap(named(options), (at) => writeFile(at, new Uint8Array(), { flag: 'wx' }));
        const kept = (made: Effect.Effect<string, PlatformError.PlatformError>) => Effect.acquireRelease(made, (at) => Effect.orDie(remove(at, { recursive: true, force: true })));

        return FileSystem.make({
            access: (at) => Effect.asVoid(stat(at)),
            copy: (from, to, { overwrite = false } = {}) => call('copy', from, () => host.copyFile(from, to, overwrite ? 0 : 1)).pipe(Effect.asVoid),
            copyFile: (from, to) => Effect.asVoid(call('copyFile', from, () => host.copyFile(from, to))),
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
            chmod: absent('chmod'),
            chown: absent('chown'),
            link: absent('link'),
            readLink: absent('readLink'),
            realPath: absent('realPath'),
            symlink: absent('symlink'),
            truncate: absent('truncate'),
            utimes: absent('utimes'),
            watch: () => Stream.unwrap(absent('watch')()),
        });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpFileSystem };
