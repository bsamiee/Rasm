import { Array, ByteSize, Effect, FileSystem, Function, Option, Order, PlatformError, Result, type Scope, Semaphore, Stream, Struct, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/errors';
import type { Sftp } from '#/sftp';
import { SftpWire } from '#/sftp-wire';
import { TreeTransfer } from '#/tree-transfer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapFsError = (method: string, path?: string) => Effect.mapError((error: SshError) => error.toPlatformError('FileSystem', method, path));

const parseTruncateSize = (length = 0): Result.Result<bigint, PlatformError.PlatformError> => (Number.isInteger(length) && length >= 0 ? Result.succeed(BigInt(length)) : Result.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'truncate', description: `invalid truncate length: ${length}` })));

const resolveCanonicalTarget = Effect.fnUntraced(function* (session: Sftp, targetPath: string): Effect.fn.Return<string, SshError> {
    const start = session.path.isAbsolute(targetPath) ? session.path.normalize(targetPath) : session.path.resolve(yield* session.realPath('.'), targetPath);
    const step = Effect.fnUntraced(function* (probe: string, tail: readonly string[]): Effect.fn.Return<string, SshError> {
        const resolved = yield* SftpWire.catchMissing(session.realPath(probe));
        return yield* Option.match(resolved, {
            onSome: (found) => Effect.succeed(tail.length === 0 ? found : session.path.join(found, ...tail.toReversed())),
            onNone: () => {
                const parent = session.path.dirname(probe);
                return parent === probe ? Effect.succeed(tail.length === 0 ? probe : session.path.join(probe, ...tail.toReversed())) : step(parent, [...tail, session.path.basename(probe)]);
            },
        });
    });
    return yield* step(start, []);
});

const buildFileHandle = Effect.fnUntraced(function* (session: Sftp, remotePath: string, flag: FileSystem.OpenFlag, mode: number | undefined): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
    const isAppend = (SftpWire.openFlagTable[flag] & SftpWire.protocol.flags.append) !== 0;
    const handle = yield* session.open(remotePath, flag, { mode }).pipe(mapFsError('open', remotePath));
    const cursor = SynchronizedRef.makeUnsafe(0n);
    const readAtPosition = (size: number, position: bigint | undefined, method: 'read' | 'readAlloc'): Effect.Effect<Option.Option<Uint8Array>, PlatformError.PlatformError> =>
        size === 0
            ? Effect.succeedNone
            : Option.fromUndefinedOr(position).pipe(
                  Option.match({
                      onSome: (pos) => handle.read(pos, size).pipe(mapFsError(method, remotePath)),
                      onNone: () =>
                          SynchronizedRef.modifyEffect(
                              cursor,
                              Effect.fnUntraced(function* (pos) {
                                  const data = yield* handle.read(pos, size).pipe(mapFsError(method, remotePath));
                                  const advance = Option.match(data, { onNone: () => 0n, onSome: ({ length }) => BigInt(length) });
                                  return [data, pos + advance];
                              }),
                          ),
                  }),
              );
    const readRange = (size: number, position: bigint | undefined, method: 'read' | 'readAlloc'): Effect.Effect<Option.Option<Uint8Array>, PlatformError.PlatformError> =>
        position !== undefined && position < 0n ? PlatformError.badArgument({ module: 'FileSystem', method, description: `negative position: ${position}` }) : readAtPosition(size, position, method);
    const writeWithMethod = (buffer: Uint8Array, method: 'write' | 'writeAll'): Effect.Effect<number, PlatformError.PlatformError> =>
        buffer.length === 0
            ? Effect.succeed(0)
            : SynchronizedRef.modifyEffect(
                  cursor,
                  Effect.fnUntraced(function* (current) {
                      const pos = isAppend ? ByteSize.toBigInt((yield* handle.stat.pipe(mapFsError(method, remotePath))).size) : current;
                      yield* handle.write(pos, buffer).pipe(mapFsError(method, remotePath));
                      return [buffer.length, isAppend ? current : pos + BigInt(buffer.length)];
                  }),
              );
    return {
        [FileSystem.FileTypeId]: FileSystem.FileTypeId,
        stat: handle.stat.pipe(mapFsError('stat', remotePath)),
        seek: (offset, from) =>
            SynchronizedRef.updateAndGetEffect(cursor, (current) => {
                const target = (from === 'start' ? 0n : current) + offset;
                return target < 0n ? PlatformError.badArgument({ module: 'FileSystem', method: 'seek', description: `seek before start: ${target}` }) : Effect.succeed(target);
            }),
        sync: handle.sync.pipe(mapFsError('sync', remotePath)),
        read: Effect.fnUntraced(function* (buffer, readOptions) {
            const data = yield* readRange(buffer.length, readOptions?.position, 'read');
            return Option.match(data, {
                onNone: () => 0,
                onSome: (bytes) => {
                    const count = Math.min(buffer.length, bytes.length);
                    buffer.set(bytes.subarray(0, count));
                    return count;
                },
            });
        }),
        readAlloc: (size, readOptions) => (!Number.isInteger(size) || size < 0 ? PlatformError.badArgument({ module: 'FileSystem', method: 'readAlloc', description: `invalid size: ${size}` }) : readRange(size, readOptions?.position, 'readAlloc')),
        truncate: (length) =>
            Result.match(parseTruncateSize(length), {
                onFailure: Function.identity,
                onSuccess: (size) => SynchronizedRef.updateEffect(cursor, (pos) => Effect.as(handle.setStat({ size }).pipe(mapFsError('truncate', remotePath)), isAppend ? pos : Order.min(Order.BigInt)(pos, size))),
            }),
        write: (buffer) => writeWithMethod(buffer, 'write'),
        writeAll: (buffer) => Effect.asVoid(writeWithMethod(buffer, 'writeAll')),
    };
});

const applyTimestamps = (session: Sftp, target: string, info: FileSystem.File.Info) => Option.map(info.mtime, (mtime) => session.setStat(target, { atime: Option.getOrElse(info.atime, () => mtime), mtime }).pipe(mapFsError('copy', target))).pipe(Effect.transposeOption, Effect.asVoid);

const listRecursive = Effect.fnUntraced(function* (session: Sftp, root: string, prefix: string): Effect.fn.Return<string[], PlatformError.PlatformError> {
    const entries = yield* session.readDirectory(root).pipe(mapFsError('readDirectory', root));
    const nested = yield* Effect.forEach(
        entries,
        Effect.fnUntraced(function* (entry) {
            const rel = session.path.join(prefix, entry.name);
            const full = session.path.join(root, entry.name);
            const resolved = entry.info.type === 'Unknown' ? yield* SftpWire.catchMissing(session.lstat(full)).pipe(mapFsError('readDirectory', full)) : Option.some(entry.info);
            return Option.exists(resolved, ({ type }) => type === 'Directory') ? [rel, ...(yield* listRecursive(session, full, rel))] : [rel];
        }),
    );
    return Array.flatten(nested);
});

const create = (session: Sftp): FileSystem.FileSystem => {
    const tempTarget = Effect.fnUntraced(function* (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined }) {
        const random = yield* Effect.serviceOption(SecureRandom.SecureRandom);
        const token = yield* Option.match(random, { onNone: () => Effect.sync(() => SecureRandom.uuidV7Unsafe()), onSome: (service) => service.uuidV7() });
        return session.path.join(options?.directory ?? '/tmp', `${options?.prefix ?? 'sftp-'}${token}${options?.suffix ?? ''}`);
    });
    const makeTempDir = (options?: Parameters<FileSystem.FileSystem['makeTempDirectory']>[0]) => Effect.tap(tempTarget(options), (target) => session.makeDirectory(target, { mode: 0o700 }).pipe(mapFsError('makeTempDirectory', target)));
    const makeTempFile = (options?: Parameters<FileSystem.FileSystem['makeTempFile']>[0]) => Effect.tap(tempTarget(options), (target) => Effect.scoped(session.openRaw(target, SftpWire.openFlagTable.wx, { mode: 0o600 })).pipe(mapFsError('makeTempFile', target)));
    return FileSystem.make({
        access: Effect.fnUntraced(
            function* (remotePath, options) {
                const info = yield* session.stat(remotePath);
                const wantRead = options?.readable === true;
                const wantWrite = options?.writable === true;
                const checkDirectory = Effect.scoped(session.openDirRaw(remotePath)).pipe(
                    Effect.asVoid,
                    Effect.when(Effect.succeed(wantRead)),
                    Effect.andThen(SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.permissionDenied, detail: `directory not writable: ${remotePath}` }, session.subject)().pipe(Effect.when(Effect.succeed(wantWrite && info.mode !== 0 && (info.mode & 0o222) === 0)))),
                );
                const checkFile = Effect.scoped(session.openRaw(remotePath, (wantRead ? SftpWire.protocol.flags.read : 0) | (wantWrite ? SftpWire.protocol.flags.write : 0))).pipe(Effect.asVoid);
                yield* (info.type === 'Directory' ? checkDirectory : checkFile).pipe(Effect.when(Effect.succeed(wantRead || wantWrite)));
            },
            (effect, remotePath) => mapFsError('access', remotePath)(effect),
        ),
        copy: Effect.fnUntraced(function* (fromPath, toPath, options) {
            const info = yield* session.lstat(fromPath).pipe(mapFsError('copy', fromPath));
            const guardSelfCopy = Effect.gen(function* () {
                const source = yield* session.realPath(fromPath).pipe(mapFsError('copy', fromPath));
                const target = yield* resolveCanonicalTarget(session, toPath).pipe(mapFsError('copy', toPath));
                const isSelfCopy = Option.isSome(session.path.resolveWithin(source, session.path.relative(source, target)));
                yield* PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy directory into itself: ${fromPath} -> ${toPath}` }).pipe(Effect.when(Effect.succeed(isSelfCopy)));
            });
            yield* guardSelfCopy.pipe(Effect.when(Effect.succeed(info.type === 'Directory')));
            const gate = Semaphore.makeUnsafe(Math.max(1, Math.floor(SftpWire.gateLimit(session.limits.maxOpenHandles, 8) / 2)));
            const remoteEnd = {
                stat: (path: string) => session.lstat(path).pipe(mapFsError('copy', path)),
                lstatOpt: (path: string) => SftpWire.catchMissing(session.lstat(path)).pipe(mapFsError('copy', path)),
                readLink: (path: string) => session.readLink(path).pipe(mapFsError('copy', path)),
                remove: (path: string) => session.remove(path, { force: true }).pipe(mapFsError('copy', path)),
                symlink: (target: string, linkPath: string) => session.symlink(target, linkPath).pipe(mapFsError('copy', linkPath)),
                mkdir: (path: string, mode: number) => session.makeDirectory(path, { recursive: true, mode }).pipe(mapFsError('copy', path)),
                readdir: (path: string) => gate.withPermit(session.readDirectory(path)).pipe(Effect.map(Array.map(Struct.get('name'))), mapFsError('copy', path)),
                join: session.path.join,
                setMode: (path: string, mode: number) => session.setStat(path, { mode }).pipe(mapFsError('copy', path)),
            };
            yield* TreeTransfer.transfer(
                {
                    source: remoteEnd,
                    dest: remoteEnd,
                    overwrite: options?.overwrite ?? false,
                    copyFile: (src, dst) => gate.withPermit(session.copyRemote(src, dst)).pipe(mapFsError('copy', src)),
                    onExists: (path) => PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: path }),
                    onUnsupported: (path, type) => PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy ${type}: ${path}` }),
                    afterNode: options?.preserveTimestamps === true ? (path, nodeInfo) => applyTimestamps(session, path, nodeInfo) : undefined,
                },
                fromPath,
                toPath,
                info,
            );
        }),
        copyFile: (fromPath, toPath) => session.copyRemote(fromPath, toPath).pipe(mapFsError('copyFile', fromPath)),
        chmod: (remotePath, mode) => session.setStat(remotePath, { mode }).pipe(mapFsError('chmod', remotePath)),
        chown: (remotePath, uid, gid) => session.setStat(remotePath, { uid, gid }).pipe(mapFsError('chown', remotePath)),
        link: (fromPath, toPath) => session.hardlink(fromPath, toPath).pipe(mapFsError('link', fromPath)),
        lstat: (remotePath) => session.lstat(remotePath).pipe(mapFsError('lstat', remotePath)),
        makeDirectory: (remotePath, options) => session.makeDirectory(remotePath, options).pipe(mapFsError('makeDirectory', remotePath)),
        makeTempDirectory: makeTempDir,
        makeTempDirectoryScoped: (options) => Effect.acquireRelease(makeTempDir(options), (dir) => Effect.ignore(session.remove(dir, { recursive: true, force: true }))),
        makeTempFile,
        makeTempFileScoped: (options) => Effect.acquireRelease(makeTempFile(options), (file) => Effect.ignore(session.remove(file, { force: true }))),
        open: (remotePath, options) => (options?.noFollow === true ? PlatformError.badArgument({ module: 'FileSystem', method: 'open', description: 'SFTP does not support noFollow' }) : buildFileHandle(session, remotePath, options?.flag ?? 'r', options?.mode)),
        readDirectory: (remotePath, options) => (options?.recursive === true ? listRecursive(session, remotePath, '') : Effect.map(session.readDirectory(remotePath).pipe(mapFsError('readDirectory', remotePath)), Array.map(Struct.get('name')))),
        readDirectoryEntries: (remotePath) => Effect.map(session.readDirectory(remotePath).pipe(mapFsError('readDirectoryEntries', remotePath)), (entries) => entries.map(({ name, info }) => ({ name, type: info.type }))),
        readFile: (remotePath) => session.readFile(remotePath).pipe(mapFsError('readFile', remotePath)),
        readLink: (remotePath) =>
            session
                .readLink(remotePath)
                .pipe(
                    Effect.mapError((error) =>
                        SshError.fields.reason.guards.Sftp(error.reason) && error.reason.code === SshError.sftpStatus.badMessage
                            ? PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readLink', pathOrDescriptor: remotePath, description: error.message, cause: error })
                            : error.toPlatformError('FileSystem', 'readLink', remotePath),
                    ),
                ),
        realPath: (remotePath) => session.realPath(remotePath).pipe(mapFsError('realPath', remotePath)),
        remove: (remotePath, options) => session.remove(remotePath, options).pipe(mapFsError('remove', remotePath)),
        rename: (oldPath, newPath) => session.rename(oldPath, newPath).pipe(mapFsError('rename', oldPath)),
        stat: (remotePath) => session.stat(remotePath).pipe(mapFsError('stat', remotePath)),
        symlink: (fromPath, toPath) => session.symlink(fromPath, toPath).pipe(mapFsError('symlink', fromPath)),
        truncate: (remotePath, length) => Effect.fromResult(parseTruncateSize(length)).pipe(Effect.flatMap((size) => session.setStat(remotePath, { size }).pipe(mapFsError('truncate', remotePath)))),
        utimes: (remotePath, atime, mtime) => session.setStat(remotePath, { atime, mtime }).pipe(mapFsError('utimes', remotePath)),
        watch: () => Stream.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'watch', description: 'SFTP does not support file watching' })),
        writeFile: (remotePath, data, options) => session.writeFile(remotePath, data, options).pipe(mapFsError('writeFile', remotePath)),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SftpFileSystem = { create } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SftpFileSystem };
