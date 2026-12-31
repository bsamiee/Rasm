import { hash } from 'node:crypto';
import { posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshConnection } from '@rasm/ssh/connection';
import { SshError } from '@rasm/ssh/errors';
import { transfer } from '@rasm/ssh/transfer';
import { fakeControlMaster } from '@rasm/testing/fake-control-master';
import { Array, Bytes, ByteSize, DateTime, Deferred, Effect, Exit, Fiber, FileSystem, Function, Option, Order, Queue, Schema, Scope, Stream, Struct } from 'effect';
import { Sshd } from '#/sshd';

// --- [VALUES] --------------------------------------------------------------------------

const KIB = 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

const digest = (bytes: Uint8Array) => hash('sha256', bytes);
const modified = (stat: FileSystem.File.Info) => Option.map(stat.mtime, (mtime) => mtime.getTime());

// --- [FIXTURES] ------------------------------------------------------------------------

const large = Uint8Array.from({ length: 2 * KIB * KIB + 137 }, (_, index) => (index ^ (index >>> 8) ^ (index >>> 16)) & 0xff);
const short = Uint8Array.from({ length: 2500 }, (_, index) => (index * 13 + 7) & 0xff);

const remote = Effect.gen(function* () {
    const { connection, run } = yield* Sshd.use(({ client }) => client('sftp'));
    const sftp = yield* connection.sftp;
    return { connection, folder: yield* sftp.makeTempDirectoryScoped(), run, sftp };
});

const serveSftp = Effect.fnUntraced(function* (sftp: NonNullable<NonNullable<Parameters<typeof fakeControlMaster>[1]>['sftp']>, peer?: Scope.Scope) {
    const control = `${yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped())}/control`;
    yield* Scope.provide(fakeControlMaster(control, { sftp }), peer ?? (yield* Effect.scope));
    return yield* SshConnection.attach(control, { name: 'master' }).sftp;
});

const shortReads: Parameters<typeof serveSftp>[0] = {
    init: (_, send) => send('version', 3, 'limits@openssh.com', '1'),
    extended: (request, send) => send('extendedReply', request.readUint32(), 4096n, 1000n, 1000n, 16n),
    read: (request, send) => {
        const id = request.readUint32();
        request.readString();
        const offset = Number(request.readUint64());
        const part = short.subarray(offset, offset + Math.min(request.readUint32(), 300));
        const [kind, ...fields] = part.length === 0 ? (['status', 1, 'eof', ''] as const) : (['data', part] as const);
        send(kind, id, ...fields);
    },
    stat: (request, send) => {
        const id = request.readUint32();
        const code = Number(request.readString().slice('/status/'.length));
        send('status', id, code, `code-${code}`, '');
    },
};

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('Sftp', (live) => {
    live.effect(
        'writes a file spanning multiple packets and streams a range across packet boundaries',
        Effect.fnUntraced(function* () {
            const { sftp, folder, run } = yield* remote;
            const file = `${folder}/large.bin`;
            yield* sftp.writeFile(file, large, { mode: 0o640 });
            const [read, summed, stat] = yield* Effect.all([sftp.readFile(file), run(['sha256sum', file]), sftp.stat(file)]);
            assert.deepStrictEqual([digest(read), summed, stat.type, ByteSize.toBigInt(stat.size), stat.mode & 0o777], [digest(large), `${digest(large)}  ${file}\n`, 'File', BigInt(large.length), 0o640]);
            const chunks = yield* Stream.runCollect(sftp.stream(file, { offset: 32_767n, bytesToRead: 65_539n, chunkSize: 4093 }));
            assert.isAbove(chunks.length, 1);
            assert.deepStrictEqual(Bytes.concat(chunks), large.subarray(32_767, 98_306));
        }),
    );

    live.effect(
        'preserves bytes and link identity when copying onto an alias and renaming the hard link',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const source = `${folder}/source`;
            const hard = `${folder}/hard`;
            const link = `${folder}/link`;
            const renamed = `${folder}/renamed`;
            yield* Effect.all([sftp.writeFileString(source, 'original'), sftp.writeFileString(renamed, 'replaced')]);
            yield* Effect.all([sftp.link(source, hard), sftp.symlink('source', link)]);
            yield* Effect.forEach([source, link, hard], (target) => sftp.copyFile(source, target));
            assert.deepStrictEqual(yield* Effect.all([sftp.readFileString(source), sftp.readFileString(hard)]), ['original', 'original']);
            assert.deepStrictEqual(yield* Effect.all([sftp.readLink(link), Effect.map(sftp.lstat(link), Struct.get('type')), sftp.realPath(link)]), ['source', 'SymbolicLink', source]);
            yield* sftp.rename(hard, renamed);
            assert.deepStrictEqual([yield* sftp.readFileString(renamed), yield* sftp.exists(hard)], ['original', false]);
            yield* sftp.writeFileString(renamed, 'changed');
            assert.strictEqual(yield* sftp.readFileString(source), 'changed');
        }),
    );

    live.effect(
        'copies through a symbolic link, preserving permissions and truncating the target to each new size',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const source = `${folder}/source`;
            const target = `${folder}/target`;
            const link = `${folder}/link`;
            yield* Effect.all([sftp.writeFile(target, short, { mode: 0o600 }), sftp.symlink('target', link)]);
            yield* Effect.forEach(
                [
                    { bytes: large, to: target },
                    { bytes: short, to: link },
                    { bytes: new Uint8Array(), to: link },
                ],
                Effect.fnUntraced(function* ({ bytes, to }) {
                    yield* sftp.writeFile(source, bytes);
                    yield* sftp.copyFile(source, to);
                    assert.deepStrictEqual([yield* sftp.readLink(link), (yield* sftp.stat(target)).mode & 0o777, digest(yield* sftp.readFile(target))], ['target', 0o600, digest(bytes)]);
                }),
            );
            yield* sftp.copyFile(source, `${folder}/empty`);
            assert.deepStrictEqual(yield* sftp.readFile(`${folder}/empty`), new Uint8Array());
        }),
    );

    live.effect(
        'reports the same readLink error as the local filesystem for a regular file',
        Effect.fnUntraced(function* () {
            const [{ sftp, folder }, fs] = yield* Effect.all([remote, FileSystem.FileSystem]);
            const local = yield* fs.makeTempFileScoped();
            yield* sftp.writeFileString(`${folder}/note`, 'kept');
            const [localError, remoteError] = yield* Effect.all([Effect.flip(fs.readLink(local)), Effect.flip(sftp.readLink(`${folder}/note`))]);
            assert.strictEqual(remoteError.reason._tag, localError.reason._tag);
        }),
    );

    live.effect(
        'appends in an existing directory and requires recursion to remove its contents',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const note = `${folder}/a/b/c/note`;
            yield* Effect.andThen(sftp.makeDirectory(`${folder}/a/b`, { recursive: true }), sftp.makeDirectory(`${folder}/a/b/c`, { recursive: true }));
            yield* sftp.makeDirectory(`${folder}/a/b/c`, { recursive: true });
            yield* sftp.writeFileString(note, 'first ', { mode: 0o600 });
            yield* Stream.run(
                Stream.map(Stream.make('second ', 'third'), (part) => new TextEncoder().encode(part)),
                sftp.sink(note, { flag: 'a' }),
            );
            const error = yield* Effect.flip(sftp.remove(`${folder}/a/b/c`));
            assert.deepStrictEqual([error.reason._tag, yield* sftp.readFileString(note)], ['DirectoryNotEmpty', 'first second third']);
            yield* Effect.andThen(sftp.remove(`${folder}/a`, { recursive: true }), sftp.remove(`${folder}/missing`, { force: true }));
            assert.isFalse(yield* sftp.exists(`${folder}/a`));
        }),
    );

    live.effect(
        'resolves a directory link before walking up to create, list and remove children',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const directory = `${folder}/alias/../tree`;
            yield* Effect.forEach(['live/sub', 'live/tree', 'tree'], (path) => sftp.makeDirectory(`${folder}/${path}`, { recursive: true }));
            yield* Effect.all([sftp.symlink('live/sub', `${folder}/alias`), sftp.writeFileString(`${folder}/live/tree/file`, 'remove'), sftp.writeFileString(`${folder}/tree/file`, 'keep')]);
            const temporary = yield* sftp.makeTempDirectory({ directory });
            yield* sftp.writeFileString(`${temporary}/child`, 'nested');
            const entries = yield* sftp.readDirectory(directory, { recursive: true });
            yield* sftp.remove(directory, { recursive: true });
            const name = posix.basename(temporary);
            assert.sameMembers(entries, ['file', name, `${name}/child`]);
            assert.deepStrictEqual([yield* sftp.exists(`${folder}/live/tree`), yield* sftp.readFileString(`${folder}/tree/file`)], [false, 'keep']);
        }),
    );

    live.effect(
        'edits a remote file through a handle that seeks, reads, writes, and truncates',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const file = `${folder}/handle.txt`;
            yield* sftp.writeFileString(file, 'hello world');
            const error = yield* Effect.flip(sftp.open(file, { flag: 'wx' }));
            assert.deepStrictEqual([error.reason._tag, yield* sftp.readFileString(file)], ['AlreadyExists', 'hello world']);
            const tail = yield* Effect.scoped(
                Effect.gen(function* () {
                    const handle = yield* sftp.open(file, { flag: 'r+' });
                    const read = yield* Effect.andThen(handle.seek(6n, 'start'), handle.readAlloc(5));
                    yield* Effect.andThen(handle.seek(6n, 'start'), handle.writeAll(new TextEncoder().encode('effect!')));
                    yield* Effect.andThen(handle.sync, handle.truncate(12));
                    return Option.map(read, (bytes) => new TextDecoder().decode(bytes));
                }),
            );
            assert.deepStrictEqual([tail, yield* sftp.readFileString(file)], [Option.some('world'), 'hello effect']);
        }),
    );

    live.effect.each([
        { label: 'seconds', time: 1_700_000_000, expectedMillis: 1_700_000_000_000 },
        { label: 'a date', time: DateTime.toDateUtc(DateTime.makeUnsafe(1_710_000_000_000)), expectedMillis: 1_710_000_000_000 },
    ])(
        'sets the modification time of a remote file given in $label',
        Effect.fnUntraced(function* ({ time, expectedMillis }) {
            const { sftp, folder } = yield* remote;
            yield* Effect.andThen(sftp.writeFileString(`${folder}/stamp`, 'stamped'), sftp.utimes(`${folder}/stamp`, time, time));
            assert.deepStrictEqual(modified(yield* sftp.stat(`${folder}/stamp`)), Option.some(expectedMillis));
        }),
    );

    live.effect(
        'lists a remote tree recursively and by glob, and copies it with its file times',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            yield* sftp.makeDirectory(`${folder}/tree/sub`, { recursive: true });
            yield* Effect.all([sftp.writeFileString(`${folder}/tree/a.ts`, 'a'), sftp.writeFileString(`${folder}/tree/sub/b.ts`, 'b')]);
            yield* Effect.andThen(sftp.utimes(`${folder}/tree/sub/b.ts`, 1_700_000_000, 1_700_000_000), sftp.copy(`${folder}/tree`, `${folder}/copy`, { preserveTimestamps: true }));
            const entries = yield* sftp.list(`${folder}/tree`);
            assert.deepStrictEqual(
                Array.sortWith(entries, ({ name }) => name, Order.String).map(({ name, longname, info }) => [name, info.type, longname.startsWith('d'), longname.endsWith(` ${name}`)]),
                [
                    ['a.ts', 'File', false, true],
                    ['sub', 'Directory', true, true],
                ],
            );
            assert.deepStrictEqual(
                yield* Effect.all([
                    Effect.map(sftp.readDirectory(`${folder}/tree`, { recursive: true }), Array.sort(Order.String)),
                    Effect.map(sftp.glob('**/*.ts', { root: `${folder}/tree` }), Array.sort(Order.String)),
                    sftp.readFileString(`${folder}/copy/sub/b.ts`),
                    Effect.map(sftp.stat(`${folder}/copy/sub/b.ts`), modified),
                ]),
                [['a.ts', 'sub', 'sub/b.ts'], ['a.ts', 'sub/b.ts'], 'b', Option.some(1_700_000_000_000)],
            );
        }),
    );

    live.effect(
        'refuses to copy a remote folder into itself, writing nothing',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            yield* sftp.makeDirectory(`${folder}/tree/deep`, { recursive: true });
            const error = yield* Effect.flip(sftp.copy(`${folder}/tree`, `${folder}/tree/deep/inside`));
            assert.deepStrictEqual([error.reason._tag, yield* sftp.readDirectory(folder, { recursive: true })], ['BadArgument', ['tree', 'tree/deep']]);
        }),
    );

    live.effect(
        'removes temporary files and directories before closing their SFTP session',
        Effect.fnUntraced(function* () {
            const { connection, folder, sftp } = yield* remote;
            const fileText = yield* Effect.gen(function* () {
                const session = yield* connection.sftp;
                const inside = yield* session.makeTempDirectoryScoped({ directory: folder, prefix: 'tmp-' });
                const file = yield* session.makeTempFileScoped({ directory: inside, prefix: 'f-', suffix: '.txt' });
                yield* session.writeFileString(file, 'temporary');
                return yield* sftp.readFileString(file);
            }).pipe(Effect.scoped);
            assert.deepStrictEqual([fileText, yield* sftp.readDirectory(folder)], ['temporary', []]);
        }),
    );

    live.effect(
        'reads the free space of a remote volume, and expands a home folder, as the remote host does',
        Effect.fnUntraced(function* () {
            const { sftp, run } = yield* remote;
            const { frsize, blocks } = yield* sftp.statvfs('/tmp');
            const [size, home] = yield* Effect.all([run(['stat', '-f', '-c', '%S %b', '/tmp']), run(['printenv', 'HOME'])]);
            assert.deepStrictEqual([`${frsize} ${blocks}\n`, `${yield* sftp.expandPath('~')}\n`], [size, home]);
        }),
    );
});

it.layer(layer, { excludeTestServices: true, concurrent: true })('Sftp over a scripted control master', (protocol) => {
    protocol.effect(
        'reads short packets through EOF and replaces a longer file when the source attributes omit size',
        Effect.fnUntraced(function* () {
            const target = new Uint8Array(new ArrayBuffer(short.length + 1, { maxByteLength: short.length + 1 }));
            const attributes: NonNullable<Parameters<typeof serveSftp>[0]['stat']> = (request, send) => send('attrs', request.readUint32(), ...(request.readString() === '/short.bin' ? [4] : [5, BigInt(target.length)]), 0o10_0644);
            const sftp = yield* serveSftp({
                ...shortReads,
                stat: attributes,
                fstat: attributes,
                write: (request, send) => {
                    const id = request.readUint32();
                    request.readString();
                    const offset = Number(request.readUint64());
                    target.set(request.readMpInt(), offset);
                    send('status', id, 0);
                },
                fsetstat: (request, send) => {
                    const id = request.readUint32();
                    request.readString();
                    request.readUint32();
                    target.buffer.resize(Number(request.readUint64()));
                    send('status', id, 0);
                },
            });
            const fs = yield* FileSystem.FileSystem;
            const path = yield* fs.makeTempFileScoped();
            const copied = yield* Queue.unbounded<bigint>();
            yield* transfer({ fs: sftp, path: '/short.bin' }, { fs, path }, { onFile: (_, { size }) => Effect.asVoid(Queue.offer(copied, size)) });
            yield* sftp.copyFile('/short.bin', '/target');
            assert.deepStrictEqual([digest(yield* fs.readFile(path)), target, yield* Queue.takeAll(copied)], [digest(short), short, [BigInt(short.length)]]);
        }),
    );

    protocol.effect.each([
        { direction: 'reads', act: (sftp: FileSystem.FileSystem) => Stream.runDrain(sftp.stream('/file')) },
        { direction: 'writes', act: (sftp: FileSystem.FileSystem) => sftp.writeFile('/file', large.subarray(0, 64 * 32 * KIB)) },
    ])(
        'keeps one channel window of $direction in flight before the server answers any',
        Effect.fnUntraced(function* ({ act }) {
            const pendingAnswers = yield* Queue.unbounded<() => void>();
            const hold =
                (code: number): NonNullable<Parameters<typeof serveSftp>[0]['read']> =>
                (request, send) => {
                    const id = request.readUint32();
                    Queue.offerUnsafe(pendingAnswers, () => send('status', id, code, '', ''));
                };
            const sftp = yield* serveSftp({ read: hold(1), write: hold(0) });
            const moving = yield* Effect.forkChild(act(sftp));
            const answers = yield* Queue.takeN(pendingAnswers, 64);
            answers.forEach((answer) => answer());
            yield* Fiber.join(moving);
        }),
    );

    protocol.effect(
        'lists a tree of 584 folders from a server that states no limits and has 256 descriptors, and answers the limits it keeps to',
        Effect.fnUntraced(function* () {
            const unread = new Set<string>();
            const inside = (path: string) => (path.split('/').length > 4 ? [] : Array.makeBy(8, (index) => `${index}`));
            const sftp = yield* serveSftp({
                opendir: (request, send) => {
                    const id = request.readUint32();
                    const path = request.readString();
                    const hasDescriptor = unread.size < 256;
                    send(hasDescriptor ? 'handle' : 'status', id, ...(hasDescriptor ? [Function.SK(unread.add(path), path)] : [4, 'Too many open files', '']));
                },
                readdir: (request, send) => {
                    const id = request.readUint32();
                    const path = request.readString();
                    const names = unread.delete(path) ? inside(path) : [];
                    const isAtEnd = names.length === 0;
                    send(isAtEnd ? 'status' : 'name', id, ...(isAtEnd ? [1, 'eof', ''] : [names.length, ...names.flatMap((name) => [name, name, 4, 0o4_0755])]));
                },
            });
            const listed = yield* sftp.readDirectory('/tree', { recursive: true });
            assert.deepStrictEqual([listed.length, sftp.limits], [584, { maxPacketLength: 256 * KIB, maxReadLength: 32 * KIB, maxWriteLength: 32 * KIB, maxOpenHandles: 64 }]);
        }),
    );

    protocol.effect(
        'reports a read whose connection drops as disconnected, in place of the end of its file',
        Effect.fnUntraced(function* () {
            const reading = yield* Deferred.make<void>();
            const peer = yield* Effect.flatMap(Effect.scope, Scope.fork);
            const sftp = yield* serveSftp(
                {
                    read: () => {
                        Deferred.doneUnsafe(reading, Exit.void);
                    },
                },
                peer,
            );
            const read = yield* sftp.readFile('/file').pipe(Effect.flip, Effect.forkChild);
            yield* Effect.andThen(Deferred.await(reading), Scope.close(peer, Exit.void));
            const { cause } = yield* Fiber.join(read);
            assert.strictEqual(Schema.is(SshError)(cause) && cause.reason._tag, 'Disconnected');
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
        { code: 23, reason: 'BadArgument' },
        { code: 25, reason: 'Busy' },
        { code: 26, reason: 'PermissionDenied' },
        { code: 28, reason: 'InvalidData' },
    ])(
        'reports SFTP status $code as a $reason platform error',
        Effect.fnUntraced(function* ({ code, reason }) {
            const sftp = yield* serveSftp(shortReads);
            assert.strictEqual((yield* Effect.flip(sftp.stat(`/status/${code}`))).reason._tag, reason);
        }),
    );

    protocol.effect.each([
        { label: 'a watch', attempt: (sftp: FileSystem.FileSystem) => Stream.runDrain(sftp.watch('/tmp')) },
        { label: 'an open refusing links', attempt: (sftp: FileSystem.FileSystem) => Effect.scoped(sftp.open('/short.bin', { noFollow: true })) },
        { label: 'a seek before the start', attempt: (sftp: FileSystem.FileSystem) => Effect.flatMap(sftp.open('/short.bin'), (file) => file.seek(-1n, 'start')) },
        { label: 'a truncate to a negative length', attempt: (sftp: FileSystem.FileSystem) => Effect.flatMap(sftp.open('/short.bin'), (file) => file.truncate(-1)) },
        { label: 'a read at a negative position', attempt: (sftp: FileSystem.FileSystem) => Effect.flatMap(sftp.open('/short.bin'), (file) => file.readAlloc(4, { position: -1n })) },
        { label: 'a time before 1970', attempt: (sftp: FileSystem.FileSystem) => sftp.utimes('/short.bin', -1, 0) },
    ])(
        'refuses $label on the remote file system as a bad argument',
        Effect.fnUntraced(function* ({ attempt }) {
            const sftp = yield* serveSftp(shortReads);
            assert.strictEqual((yield* Effect.flip(attempt(sftp))).reason._tag, 'BadArgument');
        }),
    );
});
