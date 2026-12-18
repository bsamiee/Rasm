import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { Array, Bytes, ByteSize, DateTime, Effect, FileSystem, Option, Path, PlatformError, Schema, Sink, Stream } from 'effect';
import { MuxPeer } from '#/protocol/mux-peer';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const largePayload = Uint8Array.from({ length: 2 * 1024 * 1024 + 137 }, (_, index) => (index ^ (index >>> 8) ^ (index >>> 16)) & 0xff);
const largeDigest = hash('sha256', largePayload);
const files = { top: new TextEncoder().encode('top file\n'.repeat(4096)), nested: new TextEncoder().encode('nested file\n'.repeat(4096)) };
const digests = { top: hash('sha256', files.top), nested: hash('sha256', files.nested) };

// --- [COMPOSITION] ---------------------------------------------------------------------

Sshd.describe('sftp', (methods) => {
    methods.effect(
        'transfers multi-megabyte files and reads a range across packet boundaries',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-core'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const bigFile = `${dir}/big.bin`;
            yield* sftp.writeFile(bigFile, largePayload, { mode: 0o640 });
            const readBack = yield* sftp.readFile(bigFile);
            assert.strictEqual(readBack.byteLength, largePayload.byteLength);
            assert.strictEqual(hash('sha256', readBack), largeDigest);
            assert.strictEqual((yield* ssh.run(host, ['sha256sum', bigFile])).trim(), `${largeDigest}  ${bigFile}`);
            const bigStat = yield* sftp.stat(bigFile);
            assert.strictEqual(bigStat.type, 'File');
            assert.strictEqual(ByteSize.toBigInt(bigStat.size), BigInt(largePayload.byteLength));
            assert.strictEqual(bigStat.mode & 0o777, 0o640);
            const streamed = yield* sftp.readStream(bigFile, { offset: 1027n, bytesToRead: 4099n }).pipe(Stream.runCollect);
            assert.deepStrictEqual(Bytes.concat(streamed), largePayload.subarray(1027, 5126));
        }),
    );

    methods.effect(
        'copies files including empty files and leaves a file unchanged when copied onto itself',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-copy'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const bigFile = `${dir}/big.bin`;
            yield* sftp.writeFile(bigFile, largePayload);
            const copied = `${dir}/big-copy.bin`;
            yield* sftp.copyRemote(bigFile, copied);
            assert.strictEqual(hash('sha256', yield* sftp.readFile(copied)), largeDigest);
            yield* sftp.copyRemote(copied, copied);
            assert.strictEqual(hash('sha256', yield* sftp.readFile(copied)), largeDigest);
            const emptyFile = `${dir}/empty.bin`;
            yield* sftp.writeFile(emptyFile, new Uint8Array());
            yield* sftp.copyRemote(emptyFile, `${dir}/empty-copy.bin`);
            assert.strictEqual((yield* sftp.readFile(`${dir}/empty-copy.bin`)).byteLength, 0);
        }),
    );

    methods.effect(
        'preserves content through hardlink and rename operations and resolves symbolic links',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-link'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const bigFile = `${dir}/big.bin`;
            yield* sftp.writeFile(bigFile, new TextEncoder().encode('linked-content'));
            const linked = `${dir}/big-hard.bin`;
            yield* sftp.hardlink(bigFile, linked);
            const renamed = `${dir}/big-renamed.bin`;
            yield* sftp.writeFile(renamed, new TextEncoder().encode('replaced-content'));
            yield* sftp.rename(linked, renamed);
            assert.strictEqual(new TextDecoder().decode(yield* sftp.readFile(renamed)), 'linked-content');
            assert.strictEqual((yield* sftp.stat(renamed)).type, 'File');
            assert.deepStrictEqual(yield* Effect.option(sftp.stat(linked)), Option.none());
            const sym = `${dir}/big-link`;
            yield* sftp.symlink('big.bin', sym);
            assert.strictEqual(yield* sftp.readLink(sym), 'big.bin');
            assert.strictEqual((yield* sftp.lstat(sym)).type, 'SymbolicLink');
            assert.strictEqual(yield* sftp.realPath(sym), `${dir}/big.bin`);
            const vfs = yield* sftp.statvfs(dir);
            assert.isTrue(vfs.bsize > 0n);
        }),
    );

    methods.effect(
        'creates nested directories, streams contents, lists entries and removes the tree recursively',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-directory'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const nested = `${dir}/a/b/c`;
            yield* sftp.makeDirectory(nested, { recursive: true });
            yield* Stream.make(new TextEncoder().encode('streamed-write')).pipe(Stream.run(sftp.writeSink(`${nested}/note.txt`, { mode: 0o600 })));
            assert.strictEqual(new TextDecoder().decode(yield* sftp.readFile(`${nested}/note.txt`)), 'streamed-write');
            const entries = yield* sftp.readDirectory(dir);
            assert.deepStrictEqual(entries.map(({ name }) => name).toSorted(), ['a']);
            yield* sftp.remove(`${dir}/a`, { recursive: true });
            yield* sftp.remove(`${dir}/does-not-exist`, { force: true });
            assert.deepStrictEqual(yield* Effect.option(sftp.stat(`${dir}/a`)), Option.none());
        }),
    );

    methods.effect(
        'uploads and downloads recursive trees, handles symlink modes, detects cycles, and preserves read-only directories',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, localDir, remoteDir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-tree'), fs.makeTempDirectoryScoped(), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const src = path.join(localDir, 'src');
            const readonlySub = path.join(src, 'ro');
            yield* fs.makeDirectory(readonlySub, { recursive: true });
            yield* fs.writeFileString(path.join(src, 'root.txt'), 'root-content');
            yield* fs.writeFileString(path.join(readonlySub, 'child.txt'), 'child-content');
            yield* fs.symlink('root.txt', path.join(src, 'link.txt'));
            yield* fs.chmod(readonlySub, 0o555);
            yield* Effect.addFinalizer(() => Effect.ignore(fs.chmod(readonlySub, 0o755)));
            const remotePreserved = `${remoteDir}/preserved`;
            yield* sftp.upload(src, remotePreserved, { followSymlinks: false });
            assert.strictEqual((yield* sftp.lstat(`${remotePreserved}/link.txt`)).type, 'SymbolicLink');
            assert.strictEqual(yield* sftp.readLink(`${remotePreserved}/link.txt`), 'root.txt');
            assert.strictEqual((yield* sftp.stat(`${remotePreserved}/ro`)).mode & 0o777, 0o555);
            const dlPreserved = path.join(localDir, 'dl-preserved');
            yield* sftp.download(remotePreserved, dlPreserved, { followSymlinks: false });
            yield* Effect.addFinalizer(() => Effect.ignore(fs.chmod(path.join(dlPreserved, 'ro'), 0o755)));
            assert.strictEqual((yield* fs.lstat(path.join(dlPreserved, 'link.txt'))).type, 'SymbolicLink');
            assert.strictEqual(yield* fs.readLink(path.join(dlPreserved, 'link.txt')), 'root.txt');
            assert.strictEqual(yield* fs.readFileString(path.join(dlPreserved, 'ro', 'child.txt')), 'child-content');
            assert.strictEqual((yield* fs.stat(path.join(dlPreserved, 'ro'))).mode & 0o777, 0o555);
            const cycleDir = path.join(localDir, 'cycle');
            yield* fs.makeDirectory(cycleDir);
            yield* fs.symlink(cycleDir, path.join(cycleDir, 'loop'));
            const cycleFailure = yield* Effect.flip(sftp.upload(cycleDir, `${remoteDir}/cycle-out`, { followSymlinks: true }));
            assert.isTrue(Schema.is(SshError)(cycleFailure) && cycleFailure.reason._tag === 'Protocol');
            yield* sftp.setStat(`${remotePreserved}/ro`, { mode: 0o755 });
        }),
    );

    methods.effect(
        'reads, writes, seeks, truncates, and streams a remote file',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-handle'), sshd.scratch]);
            const remoteFs = yield* ssh.fileSystem(host);
            const filePath = `${dir}/handle.txt`;
            yield* remoteFs.writeFileString(filePath, 'hello world');
            assert.isTrue(yield* remoteFs.exists(filePath));
            assert.strictEqual(yield* remoteFs.readFileString(filePath), 'hello world');
            yield* remoteFs.access(filePath, { readable: true, writable: true });
            yield* Effect.scoped(
                Effect.gen(function* () {
                    const file = yield* remoteFs.open(filePath, { flag: 'r+' });
                    assert.strictEqual(yield* file.seek(6n, 'start'), 6n);
                    const tail = yield* file.readAlloc(5);
                    assert.isTrue(Option.isSome(tail));
                    assert.strictEqual(new TextDecoder().decode(Option.getOrThrow(tail)), 'world');
                    yield* file.seek(6n, 'start');
                    yield* file.writeAll(new TextEncoder().encode('effect!'));
                    yield* file.sync;
                    yield* file.truncate(12);
                    const buf = new Uint8Array(12);
                    const count = yield* file.read(buf, { position: 0n });
                    assert.strictEqual(count, 12);
                    assert.strictEqual(new TextDecoder().decode(buf), 'hello effect');
                }),
            );
            const sinkResult = yield* remoteFs.stream(filePath).pipe(Stream.run(Sink.collect()));
            assert.strictEqual(new TextDecoder().decode(Bytes.concat(sinkResult)), 'hello effect');
        }),
    );

    methods.effect(
        'sets remote file times in seconds and as Date values',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-times'), sshd.scratch]);
            const remoteFs = yield* ssh.fileSystem(host);
            const filePath = `${dir}/stamp`;
            yield* remoteFs.writeFileString(filePath, 'timestamped');
            const epochSec = 1_700_000_000;
            yield* remoteFs.utimes(filePath, epochSec, epochSec);
            const afterNum = yield* remoteFs.stat(filePath);
            assert.strictEqual(Option.getOrThrow(afterNum.mtime).getTime(), epochSec * 1000);
            const targetDate = DateTime.toDateUtc(DateTime.makeUnsafe(1_710_000_000_000));
            yield* remoteFs.utimes(filePath, targetDate, targetDate);
            const afterDate = yield* remoteFs.stat(filePath);
            assert.strictEqual(Option.getOrThrow(afterDate.mtime).getTime(), 1_710_000_000_000);
        }),
    );

    methods.effect(
        'lists and copies remote directory trees with their file timestamps',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-fs-tree'), sshd.scratch]);
            const remoteFs = yield* ssh.fileSystem(host);
            const tree = `${dir}/tree`;
            yield* remoteFs.makeDirectory(`${tree}/sub`, { recursive: true });
            yield* remoteFs.writeFileString(`${tree}/a.ts`, 'export const a = 1;');
            yield* remoteFs.writeFileString(`${tree}/sub/b.ts`, 'export const b = 2;');
            const recursiveEntries = (yield* remoteFs.readDirectory(tree, { recursive: true })).toSorted();
            assert.deepStrictEqual(recursiveEntries, ['a.ts', 'sub', 'sub/b.ts']);
            const globbed = (yield* remoteFs.glob('**/*.ts', { root: tree })).toSorted();
            assert.deepStrictEqual(globbed, ['a.ts', 'sub/b.ts']);
            yield* remoteFs.utimes(`${tree}/sub/b.ts`, 1_700_000_000, 1_700_000_000);
            const copiedTree = `${dir}/tree-copy`;
            yield* remoteFs.copy(tree, copiedTree, { overwrite: true, preserveTimestamps: true });
            assert.strictEqual(yield* remoteFs.readFileString(`${copiedTree}/sub/b.ts`), 'export const b = 2;');
            assert.strictEqual(Option.getOrThrow((yield* remoteFs.stat(`${copiedTree}/sub/b.ts`)).mtime).getTime(), 1_700_000_000_000);
            const selfCopyErr = yield* Effect.flip(remoteFs.copy(tree, `${tree}/nested-self`));
            assert.isTrue(PlatformError.isPlatformError(selfCopyErr) && selfCopyErr.reason._tag === 'BadArgument');
        }),
    );

    methods.effect(
        'removes temporary remote files and directories when their scopes close',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-temp'), sshd.scratch]);
            const remoteFs = yield* ssh.fileSystem(host);
            const tempPath = yield* Effect.scoped(
                Effect.gen(function* () {
                    const tmpDir = yield* remoteFs.makeTempDirectoryScoped({ directory: dir, prefix: 'tmp-' });
                    const tmpFile = yield* remoteFs.makeTempFileScoped({ directory: tmpDir, prefix: 'f-', suffix: '.txt' });
                    yield* remoteFs.writeFileString(tmpFile, 'temp');
                    assert.strictEqual(yield* remoteFs.readFileString(tmpFile), 'temp');
                    return tmpDir;
                }),
            );
            assert.isFalse(yield* remoteFs.exists(tempPath));
        }),
    );

    methods.effect(
        'refuses non-overwriting file operations and preserves existing content',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-exclusive'), sshd.scratch]);
            const remoteFs = yield* ssh.fileSystem(host);
            const source = `${dir}/source`;
            const target = `${dir}/target`;
            yield* remoteFs.writeFileString(source, 'source');
            yield* remoteFs.writeFileString(target, 'target');
            const exclusive = yield* Effect.flip(remoteFs.open(target, { flag: 'wx' }));
            const copy = yield* Effect.flip(remoteFs.copy(source, target, { overwrite: false }));
            assert.deepStrictEqual([exclusive.reason._tag, copy.reason._tag, yield* remoteFs.readFileString(target)], ['AlreadyExists', 'AlreadyExists', 'target']);
        }),
    );

    methods.effect(
        'refuses non-recursive removal of a non-empty directory',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('sftp-nonempty'), sshd.scratch]);
            const remoteFs = yield* ssh.fileSystem(host);
            const tree = `${dir}/tree`;
            yield* remoteFs.makeDirectory(tree);
            yield* remoteFs.writeFileString(`${tree}/note`, 'retained');
            const failed = yield* Effect.flip(remoteFs.remove(tree));
            assert.strictEqual(failed.reason._tag, 'DirectoryNotEmpty');
            assert.strictEqual(yield* remoteFs.readFileString(`${tree}/note`), 'retained');
        }),
    );

    methods.effect(
        'uploads a folder following symlinks to their target files and directories',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, folder, made] = yield* Effect.all([sshd.client, sshd.hostFor('folders'), fs.makeTempDirectoryScoped(), sshd.scratch]);
            const source = path.join(folder, 'grown');
            yield* fs.makeDirectory(path.join(source, 'subdir'), { recursive: true });
            yield* Effect.all([fs.writeFile(path.join(source, 'copy'), files.top), fs.writeFile(path.join(source, 'subdir', 'copy'), files.nested)]);
            yield* Effect.all([fs.symlink(path.join(source, 'copy'), path.join(source, 'copy-sym')), fs.symlink(path.join(source, 'subdir'), path.join(source, 'subdir-sym'))]);
            yield* Effect.flatMap(ssh.sftp(host), (session) => session.upload(source, `${made}/up`)).pipe(Effect.scoped);
            const up = yield* ssh.run(host, ['sh', '-c', `cd ${made}/up && find . -type f | sort | xargs sha256sum`]);
            assert.deepStrictEqual(up.trim().split('\n'), [`${digests.top}  ./copy`, `${digests.top}  ./copy-sym`, `${digests.nested}  ./subdir-sym/copy`, `${digests.nested}  ./subdir/copy`]);
        }),
    );
});

it.layer(layer, { excludeTestServices: true, concurrent: true })('sftp protocol state machine (in-process Unix socket)', (methods) => {
    methods.effect(
        'negotiates SFTP v3 limits, reassembles short reads, maps SFTP status codes to PlatformError, and enforces FileSystem guards',
        Effect.fnUntraced(function* () {
            const fileContent = Uint8Array.from({ length: 2500 }, (_, index) => (index * 13 + 7) & 0xff);
            const sftpState: { buffer: Uint8Array } = { buffer: new Uint8Array() };
            const sftpHandlers: Record<number, (body: ReturnType<typeof MuxPeer.readerOf>, sendSftp: (payload: Uint8Array) => void) => void> = {
                [MuxPeer.wire.sftpInit]: (_body, sendSftp) => sendSftp(MuxPeer.sftpFrame(MuxPeer.wire.sftpVersion, MuxPeer.u32(3), MuxPeer.str('limits@openssh.com'), MuxPeer.str('1'))),
                [MuxPeer.wire.sftpExtended]: (body, sendSftp) => sendSftp(MuxPeer.sftpFrame(MuxPeer.wire.sftpExtendedReply, MuxPeer.u32(body.u32()), MuxPeer.u64(4096n), MuxPeer.u64(64n), MuxPeer.u64(64n), MuxPeer.u64(16n))),
                [MuxPeer.wire.sftpOpen]: (body, sendSftp) => sendSftp(MuxPeer.sftpFrame(MuxPeer.wire.sftpHandle, MuxPeer.u32(body.u32()), MuxPeer.str('h1'))),
                [MuxPeer.wire.sftpFstat]: (body, sendSftp) => sendSftp(MuxPeer.sftpFrame(MuxPeer.wire.sftpAttrs, MuxPeer.u32(body.u32()), MuxPeer.u32(0x01), MuxPeer.u64(BigInt(fileContent.length)))),
                [MuxPeer.wire.sftpRead]: (body, sendSftp) => {
                    const id = body.u32();
                    body.text();
                    const offset = Number(body.u64());
                    const length = body.u32();
                    const part = fileContent.subarray(offset, offset + Math.min(length, 300));
                    sendSftp(part.length === 0 ? MuxPeer.sftpFrame(MuxPeer.wire.sftpStatus, MuxPeer.u32(id), MuxPeer.u32(1), MuxPeer.str('eof'), MuxPeer.str('')) : MuxPeer.sftpFrame(MuxPeer.wire.sftpData, MuxPeer.u32(id), MuxPeer.blob(part)));
                },
                [MuxPeer.wire.sftpClose]: (body, sendSftp) => sendSftp(MuxPeer.sftpFrame(MuxPeer.wire.sftpStatus, MuxPeer.u32(body.u32()), MuxPeer.u32(0), MuxPeer.str('ok'), MuxPeer.str(''))),
                [MuxPeer.wire.sftpStat]: (body, sendSftp) => {
                    const id = body.u32();
                    const code = Number(body.text().slice('/status/'.length));
                    sendSftp(MuxPeer.sftpFrame(MuxPeer.wire.sftpStatus, MuxPeer.u32(id), MuxPeer.u32(code), MuxPeer.str(`code-${code}`), MuxPeer.str('')));
                },
            };
            const { ssh, host } = yield* MuxPeer.serve({
                onOpen: ({ send }) => send(MuxPeer.channelFrame(MuxPeer.wire.confirm, 0, MuxPeer.u32(7), MuxPeer.u32(256 * 1024), MuxPeer.u32(32_768))),
                onRequest: (_request, { send }) => send(MuxPeer.channelFrame(MuxPeer.wire.success, 0)),
                onData: (chunk, { send }) => {
                    const drained = MuxPeer.drainFrames(Bytes.concat([sftpState.buffer, chunk]));
                    sftpState.buffer = drained.rest;
                    drained.frames.forEach((sftpPacket) => {
                        const body = MuxPeer.readerOf(sftpPacket);
                        sftpHandlers[body.u8()]?.(body, (payload) => send(MuxPeer.channelFrame(MuxPeer.wire.data, 0, MuxPeer.blob(payload))));
                    });
                },
            });
            const sftp = yield* ssh.sftp(host);
            assert.deepStrictEqual(sftp.limits, { maxPacketLength: 32_768, maxReadLength: 1024, maxWriteLength: 1024, maxOpenHandles: 16 });
            assert.deepStrictEqual(yield* sftp.readFile('/short.bin'), fileContent);
            const remoteFs = sftp.toFileSystem();
            const statusCases = [
                { code: 2, expected: 'NotFound' },
                { code: 3, expected: 'PermissionDenied' },
                { code: 4, expected: 'Unknown' },
                { code: 5, expected: 'InvalidData' },
                { code: 9, expected: 'BadResource' },
                { code: 11, expected: 'AlreadyExists' },
                { code: 17, expected: 'Busy' },
                { code: 18, expected: 'DirectoryNotEmpty' },
            ] as const;
            const actualTags = yield* Effect.forEach(statusCases, ({ code }) =>
                remoteFs.stat(`/status/${code}`).pipe(
                    Effect.flip,
                    Effect.map((error) => error.reason._tag),
                ),
            );
            assert.deepStrictEqual(
                actualTags,
                Array.map(statusCases, ({ expected }) => expected),
            );
            const [watchErr, noFollow, negSeekErr, negTruncErr, negReadErr] = yield* Effect.all([
                remoteFs.watch('/tmp').pipe(Stream.runDrain, Effect.flip),
                remoteFs.open('/short.bin', { noFollow: true }).pipe(Effect.flip),
                remoteFs.open('/short.bin', { flag: 'r' }).pipe(
                    Effect.flatMap((file) => Effect.flip(file.seek(-1n, 'start'))),
                    Effect.scoped,
                ),
                remoteFs.open('/short.bin', { flag: 'r' }).pipe(
                    Effect.flatMap((file) => Effect.flip(file.truncate(-1))),
                    Effect.scoped,
                ),
                remoteFs.open('/short.bin', { flag: 'r' }).pipe(
                    Effect.flatMap((file) => Effect.flip(file.readAlloc(4, { position: -1n }))),
                    Effect.scoped,
                ),
            ]);
            assert.isTrue(PlatformError.isPlatformError(watchErr) && watchErr.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(noFollow) && noFollow.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(negSeekErr) && negSeekErr.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(negTruncErr) && negTruncErr.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(negReadErr) && negReadErr.reason._tag === 'BadArgument');
        }),
    );
});
