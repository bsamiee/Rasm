import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { Array, Bytes, ByteSize, DateTime, Effect, FileSystem, Option, Order, Path, PlatformError, Schema, Sink, Stream } from 'effect';
import { controlMaster } from '#/protocol/control-master';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const large = Uint8Array.from({ length: 2 * 1024 * 1024 + 137 }, (_, index) => (index ^ (index >>> 8) ^ (index >>> 16)) & 0xff);
const short = Uint8Array.from({ length: 2500 }, (_, index) => (index * 13 + 7) & 0xff);
const texts = { top: new TextEncoder().encode('top file\n'.repeat(4096)), nested: new TextEncoder().encode('nested file\n'.repeat(4096)) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const digest = (bytes: Uint8Array) => hash('sha256', bytes);
const modified = (stat: FileSystem.File.Info) => Option.map(stat.mtime, (at) => at.getTime());
const served = controlMaster({
    open: (send) => send.channel('confirm', [0, 7, 256 * 1024, 32_768]),
    request: (_, send) => send.channel('success', [0]),
    sftp: {
        init: (_, send) => send.sftp('version', [3, 'limits@openssh.com', '1']),
        extended: (packet, send) => send.sftp('extendedReply', [packet.u32(), 4096n, 64n, 64n, 16n]),
        open: (packet, send) => send.sftp('handle', [packet.u32(), 'h1']),
        fstat: (packet, send) => send.sftp('attrs', [packet.u32(), 0x01, BigInt(short.length)]),
        read: (packet, send) => {
            const id = packet.u32();
            packet.text();
            const offset = Number(packet.u64());
            const length = packet.u32();
            const part = short.subarray(offset, offset + Math.min(length, 300));
            return part.length === 0 ? send.sftp('status', [id, 1, 'eof', '']) : send.sftp('data', [id, part]);
        },
        close: (packet, send) => send.sftp('status', [packet.u32(), 0, 'ok', '']),
        stat: (packet, send) => {
            const id = packet.u32();
            const code = Number(packet.text().slice('/status/'.length));
            return send.sftp('status', [id, code, `code-${code}`, '']);
        },
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('Sftp', (live) => {
    live.effect(
        'writes a file of several megabytes the remote host reads back with the same digest, size, and mode',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('written'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const file = `${folder}/large.bin`;
            yield* sftp.writeFile(file, large, { mode: 0o640 });
            const read = yield* sftp.readFile(file);
            const summed = yield* ssh.run(host, ['sha256sum', file]);
            const stat = yield* sftp.stat(file);
            assert.deepStrictEqual([digest(read), summed, stat.type, ByteSize.toBigInt(stat.size), stat.mode & 0o777], [digest(large), `${digest(large)}  ${file}\n`, 'File', BigInt(large.length), 0o640]);
        }),
    );

    live.effect(
        'streams a range of a file that crosses packet boundaries',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('ranged'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            yield* sftp.writeFile(`${folder}/large.bin`, large);
            assert.deepStrictEqual(Bytes.concat(yield* Stream.runCollect(sftp.readStream(`${folder}/large.bin`, { offset: 1027n, bytesToRead: 4099n }))), large.subarray(1027, 5126));
        }),
    );

    live.effect(
        'copies a remote file, an empty file, and a file onto itself without changing their content',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('copied'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            yield* Effect.all([sftp.writeFile(`${folder}/large.bin`, large), sftp.writeFile(`${folder}/empty.bin`, new Uint8Array())]);
            yield* Effect.all([sftp.copyRemote(`${folder}/large.bin`, `${folder}/copy.bin`), sftp.copyRemote(`${folder}/empty.bin`, `${folder}/empty-copy.bin`), sftp.copyRemote(`${folder}/large.bin`, `${folder}/large.bin`)]);
            const read = yield* Effect.forEach(['copy.bin', 'empty-copy.bin', 'large.bin'], (name) => Effect.map(sftp.readFile(`${folder}/${name}`), digest));
            assert.deepStrictEqual(read, [digest(large), digest(new Uint8Array()), digest(large)]);
        }),
    );

    live.effect(
        'renames a hard link over an existing file, leaving the content of the linked file under the new name',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('linked'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            yield* Effect.all([sftp.writeFile(`${folder}/source`, new TextEncoder().encode('linked')), sftp.writeFile(`${folder}/target`, new TextEncoder().encode('replaced'))]);
            yield* Effect.andThen(sftp.hardlink(`${folder}/source`, `${folder}/link`), sftp.rename(`${folder}/link`, `${folder}/target`));
            assert.deepStrictEqual([new TextDecoder().decode(yield* sftp.readFile(`${folder}/target`)), yield* Effect.option(sftp.stat(`${folder}/link`))], ['linked', Option.none()]);
        }),
    );

    live.effect(
        'reads, stats, and resolves a relative symbolic link',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('symbolic'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            yield* Effect.andThen(sftp.writeFile(`${folder}/target`, new Uint8Array()), sftp.symlink('target', `${folder}/link`));
            assert.deepStrictEqual(yield* Effect.all([sftp.readLink(`${folder}/link`), Effect.map(sftp.lstat(`${folder}/link`), (stat) => stat.type), sftp.realPath(`${folder}/link`)]), ['target', 'SymbolicLink', `${folder}/target`]);
        }),
    );

    live.effect(
        'creates nested folders, writes through a sink, lists entries, and removes the tree and a missing path it is told to force',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('folders'), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            yield* sftp.makeDirectory(`${folder}/a/b/c`, { recursive: true });
            yield* Stream.run(Stream.make(new TextEncoder().encode('streamed')), sftp.writeSink(`${folder}/a/b/c/note`, { mode: 0o600 }));
            const [note, entries] = yield* Effect.all([sftp.readFile(`${folder}/a/b/c/note`), sftp.readDirectory(folder)]);
            yield* Effect.andThen(sftp.remove(`${folder}/a`, { recursive: true }), sftp.remove(`${folder}/missing`, { force: true }));
            assert.deepStrictEqual([new TextDecoder().decode(note), entries.map(({ name }) => name), yield* Effect.option(sftp.stat(`${folder}/a`))], ['streamed', ['a'], Option.none()]);
        }),
    );

    live.effect(
        'uploads and downloads a tree keeping a symbolic link as a link and a read-only folder read-only',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, local, remote] = yield* Effect.all([sshd.client, sshd.destination('trees'), fs.makeTempDirectoryScoped(), sshd.scratch]);
            const sftp = yield* ssh.sftp(host);
            const source = path.join(local, 'source');
            const copied = path.join(local, 'copied');
            yield* fs.makeDirectory(path.join(source, 'locked'), { recursive: true });
            yield* Effect.all([fs.writeFileString(path.join(source, 'root.txt'), 'root'), fs.writeFileString(path.join(source, 'locked', 'child.txt'), 'child'), fs.symlink('root.txt', path.join(source, 'link.txt'))]);
            yield* Effect.acquireRelease(fs.chmod(path.join(source, 'locked'), 0o555), () => Effect.ignore(fs.chmod(path.join(source, 'locked'), 0o755)));
            yield* Effect.acquireRelease(sftp.upload(source, `${remote}/tree`, { followSymlinks: false }), () => Effect.ignore(sftp.setStat(`${remote}/tree/locked`, { mode: 0o755 })));
            yield* Effect.acquireRelease(sftp.download(`${remote}/tree`, copied, { followSymlinks: false }), () => Effect.ignore(fs.chmod(path.join(copied, 'locked'), 0o755)));
            assert.deepStrictEqual(
                yield* Effect.all([
                    sftp.readLink(`${remote}/tree/link.txt`),
                    Effect.map(sftp.stat(`${remote}/tree/locked`), (stat) => stat.mode & 0o777),
                    fs.readLink(path.join(copied, 'link.txt')),
                    fs.readFileString(path.join(copied, 'locked', 'child.txt')),
                    Effect.map(fs.stat(path.join(copied, 'locked')), (stat) => stat.mode & 0o777),
                ]),
                ['root.txt', 0o555, 'root.txt', 'child', 0o555],
            );
        }),
    );

    live.effect(
        'refuses to upload a folder holding a symbolic link back to itself when following links',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, local, remote] = yield* Effect.all([sshd.client, sshd.destination('cycled'), fs.makeTempDirectoryScoped(), sshd.scratch]);
            yield* fs.symlink(local, path.join(local, 'loop'));
            const refused = yield* ssh.sftp(host).pipe(
                Effect.flatMap((sftp) => sftp.upload(local, `${remote}/cycle`, { followSymlinks: true })),
                Effect.flip,
            );
            assert.strictEqual(Schema.is(SshError)(refused) && refused.reason._tag, 'Protocol');
        }),
    );

    live.effect(
        'uploads a folder following symbolic links to their target files and folders',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, local, remote] = yield* Effect.all([sshd.client, sshd.destination('followed'), fs.makeTempDirectoryScoped(), sshd.scratch]);
            yield* fs.makeDirectory(path.join(local, 'subdir'));
            yield* Effect.all([fs.writeFile(path.join(local, 'copy'), texts.top), fs.writeFile(path.join(local, 'subdir', 'copy'), texts.nested)]);
            yield* Effect.all([fs.symlink(path.join(local, 'copy'), path.join(local, 'copy-sym')), fs.symlink(path.join(local, 'subdir'), path.join(local, 'subdir-sym'))]);
            yield* Effect.flatMap(ssh.sftp(host), (sftp) => sftp.upload(local, `${remote}/up`));
            const listed = yield* ssh.run(host, ['sh', '-c', `cd ${remote}/up && find . -type f | sort | xargs sha256sum`]);
            assert.deepStrictEqual(listed.trim().split('\n'), [`${digest(texts.top)}  ./copy`, `${digest(texts.top)}  ./copy-sym`, `${digest(texts.nested)}  ./subdir-sym/copy`, `${digest(texts.nested)}  ./subdir/copy`]);
        }),
    );

    live.effect(
        'edits a remote file through a handle that seeks, reads, writes, and truncates',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('handled'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            const file = `${folder}/handle.txt`;
            yield* remote.writeFileString(file, 'hello world');
            const tail = yield* Effect.scoped(
                Effect.gen(function* () {
                    const handle = yield* remote.open(file, { flag: 'r+' });
                    const read = yield* Effect.andThen(handle.seek(6n, 'start'), handle.readAlloc(5));
                    yield* Effect.andThen(handle.seek(6n, 'start'), handle.writeAll(new TextEncoder().encode('effect!')));
                    yield* Effect.andThen(handle.sync, handle.truncate(12));
                    return Option.map(read, (bytes) => new TextDecoder().decode(bytes));
                }),
            );
            assert.deepStrictEqual([tail, yield* remote.readFileString(file), new TextDecoder().decode(Bytes.concat(yield* Stream.run(remote.stream(file), Sink.collect())))], [Option.some('world'), 'hello effect', 'hello effect']);
        }),
    );

    live.effect.each([
        { label: 'seconds', time: 1_700_000_000, at: 1_700_000_000_000 },
        { label: 'a date', time: DateTime.toDateUtc(DateTime.makeUnsafe(1_710_000_000_000)), at: 1_710_000_000_000 },
    ])(
        'sets the modification time of a remote file given in $label',
        Effect.fnUntraced(function* ({ time, at }) {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('stamped'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            yield* Effect.andThen(remote.writeFileString(`${folder}/stamp`, 'stamped'), remote.utimes(`${folder}/stamp`, time, time));
            assert.deepStrictEqual(modified(yield* remote.stat(`${folder}/stamp`)), Option.some(at));
        }),
    );

    live.effect(
        'lists a remote tree recursively and by glob, and copies it with its file times',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('listed'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            yield* remote.makeDirectory(`${folder}/tree/sub`, { recursive: true });
            yield* Effect.all([remote.writeFileString(`${folder}/tree/a.ts`, 'a'), remote.writeFileString(`${folder}/tree/sub/b.ts`, 'b')]);
            yield* Effect.andThen(remote.utimes(`${folder}/tree/sub/b.ts`, 1_700_000_000, 1_700_000_000), remote.copy(`${folder}/tree`, `${folder}/copy`, { preserveTimestamps: true }));
            assert.deepStrictEqual(
                yield* Effect.all([
                    Effect.map(remote.readDirectory(`${folder}/tree`, { recursive: true }), Array.sort(Order.String)),
                    Effect.map(remote.glob('**/*.ts', { root: `${folder}/tree` }), Array.sort(Order.String)),
                    remote.readFileString(`${folder}/copy/sub/b.ts`),
                    Effect.map(remote.stat(`${folder}/copy/sub/b.ts`), modified),
                ]),
                [['a.ts', 'sub', 'sub/b.ts'], ['a.ts', 'sub/b.ts'], 'b', Option.some(1_700_000_000_000)],
            );
        }),
    );

    live.effect(
        'refuses to copy a remote folder into itself',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('nested'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            yield* remote.makeDirectory(`${folder}/tree`);
            const refused = yield* Effect.flip(remote.copy(`${folder}/tree`, `${folder}/tree/inside`));
            assert.strictEqual(PlatformError.isPlatformError(refused) && refused.reason._tag, 'BadArgument');
        }),
    );

    live.effect(
        'removes a remote temporary folder and the file in it when their scope closes',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('temporary'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            const made = yield* Effect.scoped(
                Effect.gen(function* () {
                    const inside = yield* remote.makeTempDirectoryScoped({ directory: folder, prefix: 'tmp-' });
                    const file = yield* remote.makeTempFileScoped({ directory: inside, prefix: 'f-', suffix: '.txt' });
                    yield* remote.writeFileString(file, 'temporary');
                    return inside;
                }),
            );
            assert.isFalse(yield* remote.exists(made));
        }),
    );

    live.effect(
        'refuses an exclusive open and a copy without overwrite onto an existing file, leaving its content',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('exclusive'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            yield* Effect.all([remote.writeFileString(`${folder}/source`, 'source'), remote.writeFileString(`${folder}/target`, 'target')]);
            const [exclusive, copied] = yield* Effect.all([Effect.flip(remote.open(`${folder}/target`, { flag: 'wx' })), Effect.flip(remote.copy(`${folder}/source`, `${folder}/target`, { overwrite: false }))]);
            assert.deepStrictEqual([exclusive.reason._tag, copied.reason._tag, yield* remote.readFileString(`${folder}/target`)], ['AlreadyExists', 'AlreadyExists', 'target']);
        }),
    );

    live.effect(
        'refuses to remove a folder holding a file without recursion, leaving the file',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('nonempty'), sshd.scratch]);
            const remote = yield* ssh.fileSystem(host);
            yield* Effect.andThen(remote.makeDirectory(`${folder}/tree`), remote.writeFileString(`${folder}/tree/note`, 'kept'));
            const refused = yield* Effect.flip(remote.remove(`${folder}/tree`));
            assert.deepStrictEqual([refused.reason._tag, yield* remote.readFileString(`${folder}/tree/note`)], ['DirectoryNotEmpty', 'kept']);
        }),
    );
});

it.layer(layer, { excludeTestServices: true, concurrent: true })('Sftp over a control master', (protocol) => {
    protocol.effect(
        'reads a file whose reads the server answers short under the limits it states',
        Effect.fnUntraced(function* () {
            const { ssh, host } = yield* served;
            assert.deepStrictEqual(yield* Effect.flatMap(ssh.sftp(host), (sftp) => sftp.readFile('/short.bin')), short);
        }),
    );

    protocol.effect.each([
        { code: 2, reason: 'NotFound' },
        { code: 3, reason: 'PermissionDenied' },
        { code: 4, reason: 'Unknown' },
        { code: 5, reason: 'InvalidData' },
        { code: 9, reason: 'BadResource' },
        { code: 11, reason: 'AlreadyExists' },
        { code: 17, reason: 'Busy' },
        { code: 18, reason: 'DirectoryNotEmpty' },
    ])(
        'reports SFTP status $code as a $reason platform error',
        Effect.fnUntraced(function* ({ code, reason }) {
            const { ssh, host } = yield* served;
            const remote = yield* ssh.fileSystem(host);
            assert.strictEqual((yield* Effect.flip(remote.stat(`/status/${code}`))).reason._tag, reason);
        }),
    );

    protocol.effect.each([
        { label: 'a watch', refused: (remote: FileSystem.FileSystem) => Stream.runDrain(remote.watch('/tmp')) },
        { label: 'an open refusing links', refused: (remote: FileSystem.FileSystem) => Effect.scoped(remote.open('/short.bin', { noFollow: true })) },
        {
            label: 'a seek before the start',
            refused: (remote: FileSystem.FileSystem) =>
                remote.open('/short.bin').pipe(
                    Effect.flatMap((file) => file.seek(-1n, 'start')),
                    Effect.scoped,
                ),
        },
        {
            label: 'a truncate to a negative length',
            refused: (remote: FileSystem.FileSystem) =>
                remote.open('/short.bin').pipe(
                    Effect.flatMap((file) => file.truncate(-1)),
                    Effect.scoped,
                ),
        },
        {
            label: 'a read at a negative position',
            refused: (remote: FileSystem.FileSystem) =>
                remote.open('/short.bin').pipe(
                    Effect.flatMap((file) => file.readAlloc(4, { position: -1n })),
                    Effect.scoped,
                ),
        },
    ])(
        'refuses $label on the remote file system as a bad argument',
        Effect.fnUntraced(function* ({ refused }) {
            const { ssh, host } = yield* served;
            const failed = yield* ssh.fileSystem(host).pipe(Effect.flatMap(refused), Effect.flip);
            assert.strictEqual(PlatformError.isPlatformError(failed) && failed.reason._tag, 'BadArgument');
        }),
    );
});
