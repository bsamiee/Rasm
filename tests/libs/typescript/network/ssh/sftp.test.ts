import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshConnection } from '@rasm/ssh/connection';
import { SshError } from '@rasm/ssh/errors';
import { fakeControlMaster } from '@rasm/testing/fake-control-master';
import { Array, Bytes, ByteSize, DateTime, Deferred, Effect, Exit, Fiber, FileSystem, Function, Option, Order, Queue, Schema, Scope, Stream, Struct } from 'effect';
import { Sshd } from '#/sshd';

// --- [OPERATIONS] ----------------------------------------------------------------------

const digest = (bytes: Uint8Array) => hash('sha256', bytes);
const modified = (stat: FileSystem.File.Info) => Option.map(stat.mtime, (mtime) => mtime.getTime());

// --- [FIXTURES] ------------------------------------------------------------------------

const KIB = 1024;
const large = Uint8Array.from({ length: 2 * KIB * KIB + 137 }, (_, index) => (index ^ (index >>> 8) ^ (index >>> 16)) & 0xff);
const short = Uint8Array.from({ length: 2500 }, (_, index) => (index * 13 + 7) & 0xff);

const remote = Effect.gen(function* () {
    const sshd = yield* Sshd;
    const [{ connection, run }, folder] = yield* Effect.all([sshd.client('sftp'), sshd.scratch]);
    return { folder, run, sftp: yield* connection.sftp };
});

const serveSftp = Effect.fnUntraced(function* (sftp: NonNullable<NonNullable<Parameters<typeof fakeControlMaster>[1]>['sftp']>, peer?: Scope.Scope) {
    const control = `${yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped())}/control`;
    yield* Scope.provide(fakeControlMaster(control, { sftp }), peer ?? (yield* Effect.scope));
    return yield* SshConnection.attach(control, { name: 'master' }).sftp;
});
const shortReads: Parameters<typeof serveSftp>[0] = {
    init: (_, send) => send('version', 3, 'limits@openssh.com', '1'),
    extended: (request, send) => send('extendedReply', request.readUint32(), 4096n, 1000n, 1000n, 16n),
    open: (request, send) => send('handle', request.readUint32(), 'h1'),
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
        'writes a file of several megabytes the remote host reads back with the same digest, size, and mode',
        Effect.fnUntraced(function* () {
            const { sftp, folder, run } = yield* remote;
            const file = `${folder}/large.bin`;
            yield* sftp.writeFile(file, large, { mode: 0o640 });
            const [read, summed, stat] = yield* Effect.all([sftp.readFile(file), run(['sha256sum', file]), sftp.stat(file)]);
            assert.deepStrictEqual([digest(read), summed, stat.type, ByteSize.toBigInt(stat.size), stat.mode & 0o777], [digest(large), `${digest(large)}  ${file}\n`, 'File', BigInt(large.length), 0o640]);
        }),
    );

    live.effect(
        'streams a range of a file that crosses packet boundaries',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const file = `${folder}/range.bin`;
            yield* sftp.writeFile(file, large);
            const chunks = yield* Stream.runCollect(sftp.stream(file, { offset: 32_767n, bytesToRead: 65_539n, chunkSize: 4093 }));
            assert.isAbove(chunks.length, 1);
            assert.deepStrictEqual(Bytes.concat(chunks), large.subarray(32_767, 98_306));
        }),
    );

    live.effect(
        'copies a remote file, an empty file, and a file onto itself without changing their content',
        Effect.fnUntraced(function* () {
            const { sftp, folder, run } = yield* remote;
            const files = { large: `${folder}/large.bin`, copy: `${folder}/copy.bin`, empty: `${folder}/empty.bin`, emptyCopy: `${folder}/empty-copy.bin`, link: `${folder}/link.bin` };
            const empty = new Uint8Array();
            yield* Effect.all([sftp.writeFile(files.large, large), sftp.writeFile(files.copy, short), sftp.writeFile(files.empty, empty), sftp.symlink('large.bin', files.link)]);
            yield* Effect.all([sftp.copyFile(files.large, files.copy), sftp.copyFile(files.empty, files.emptyCopy), sftp.copyFile(files.large, files.large), sftp.copyFile(files.large, files.link)]);
            assert.strictEqual(yield* run(['sha256sum', files.copy, files.emptyCopy, files.large]), `${digest(large)}  ${files.copy}\n${digest(empty)}  ${files.emptyCopy}\n${digest(large)}  ${files.large}\n`);
        }),
    );

    live.effect(
        'renames a hard link over an existing file, leaving the content of the linked file under the new name',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            yield* Effect.all([sftp.writeFileString(`${folder}/source`, 'linked'), sftp.writeFileString(`${folder}/target`, 'replaced')]);
            yield* Effect.andThen(sftp.link(`${folder}/source`, `${folder}/link`), sftp.rename(`${folder}/link`, `${folder}/target`));
            assert.deepStrictEqual([yield* sftp.readFileString(`${folder}/target`), yield* sftp.exists(`${folder}/link`)], ['linked', false]);
        }),
    );

    live.effect(
        'reads, stats, and resolves a relative symbolic link',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            yield* Effect.andThen(sftp.writeFile(`${folder}/target`, new Uint8Array()), sftp.symlink('target', `${folder}/link`));
            assert.deepStrictEqual(yield* Effect.all([sftp.readLink(`${folder}/link`), Effect.map(sftp.lstat(`${folder}/link`), Struct.get('type')), sftp.realPath(`${folder}/link`)]), ['target', 'SymbolicLink', `${folder}/target`]);
        }),
    );

    live.effect(
        'refuses the target of a file that is no link as the file system of this machine does',
        Effect.fnUntraced(function* () {
            const [{ sftp, folder }, fs] = yield* Effect.all([remote, FileSystem.FileSystem]);
            const local = yield* fs.makeTempFileScoped();
            yield* sftp.writeFileString(`${folder}/note`, 'kept');
            const [theirs, ours] = yield* Effect.all([Effect.flip(fs.readLink(local)), Effect.flip(sftp.readLink(`${folder}/note`))]);
            assert.strictEqual(ours.reason._tag, theirs.reason._tag);
        }),
    );

    live.effect(
        'creates nested folders again where they exist, appends through a sink, and removes the tree and a missing path it is told to force',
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
            const read = yield* sftp.readFileString(note);
            yield* Effect.andThen(sftp.remove(`${folder}/a`, { recursive: true }), sftp.remove(`${folder}/missing`, { force: true }));
            assert.deepStrictEqual([read, yield* sftp.exists(`${folder}/a`)], ['first second third', false]);
        }),
    );

    live.effect(
        'edits a remote file through a handle that seeks, reads, writes, and truncates',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const file = `${folder}/handle.txt`;
            yield* sftp.writeFileString(file, 'hello world');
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
            const refused = yield* Effect.flip(sftp.copy(`${folder}/tree`, `${folder}/tree/deep/inside`));
            assert.deepStrictEqual([refused.reason._tag, yield* sftp.readDirectory(folder, { recursive: true })], ['BadArgument', ['tree', 'tree/deep']]);
        }),
    );

    live.effect(
        'removes a remote temporary folder and the file in it as the scope their session shares closes',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ connection, run }, folder] = yield* Effect.all([sshd.client('temporary'), sshd.scratch]);
            const fileText = yield* Effect.gen(function* () {
                const sftp = yield* connection.sftp;
                const inside = yield* sftp.makeTempDirectoryScoped({ directory: folder, prefix: 'tmp-' });
                const file = yield* sftp.makeTempFileScoped({ directory: inside, prefix: 'f-', suffix: '.txt' });
                yield* sftp.writeFileString(file, 'temporary');
                return yield* run(['cat', file]);
            }).pipe(Effect.scoped);
            assert.deepStrictEqual([fileText, yield* run(['ls', '-A', folder])], ['temporary', '']);
        }),
    );

    live.effect(
        'refuses an exclusive open of an existing file, leaving its content',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            yield* sftp.writeFileString(`${folder}/target`, 'target');
            const refused = yield* Effect.flip(sftp.open(`${folder}/target`, { flag: 'wx' }));
            assert.deepStrictEqual([refused.reason._tag, yield* sftp.readFileString(`${folder}/target`)], ['AlreadyExists', 'target']);
        }),
    );

    live.effect(
        'refuses to remove a folder holding a file without recursion, leaving the file',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            yield* Effect.andThen(sftp.makeDirectory(`${folder}/tree`), sftp.writeFileString(`${folder}/tree/note`, 'kept'));
            const refused = yield* Effect.flip(sftp.remove(`${folder}/tree`));
            assert.deepStrictEqual([refused.reason._tag, yield* sftp.readFileString(`${folder}/tree/note`)], ['DirectoryNotEmpty', 'kept']);
        }),
    );

    live.effect(
        'reads the free space of a remote volume, and expands a home folder, as the remote host does',
        Effect.fnUntraced(function* () {
            const { sftp, run } = yield* remote;
            const { frsize, blocks } = yield* sftp.statvfs('/tmp');
            const [size, home] = yield* Effect.all([run(['stat', '-f', '-c', '%S %b', '/tmp']), run(['sh', '-c', 'cd ~ && pwd'])]);
            assert.deepStrictEqual([`${frsize} ${blocks}\n`, `${yield* sftp.expandPath('~')}\n`], [size, home]);
        }),
    );
});

it.layer(layer, { excludeTestServices: true, concurrent: true })('Sftp over a scripted control master', (protocol) => {
    protocol.effect(
        'reads a file whose reads the server answers short under the limits it states',
        Effect.fnUntraced(function* () {
            const sftp = yield* serveSftp(shortReads);
            assert.deepStrictEqual(yield* sftp.readFile('/short.bin'), short);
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
            const sftp = yield* serveSftp({ open: (request, send) => send('handle', request.readUint32(), 'h1'), read: hold(1), write: hold(0) });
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
                    open: (request, send) => send('handle', request.readUint32(), 'h1'),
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
        { label: 'a watch', refused: (sftp: FileSystem.FileSystem) => Stream.runDrain(sftp.watch('/tmp')) },
        { label: 'an open refusing links', refused: (sftp: FileSystem.FileSystem) => Effect.scoped(sftp.open('/short.bin', { noFollow: true })) },
        {
            label: 'a seek before the start',
            refused: (sftp: FileSystem.FileSystem) =>
                sftp.open('/short.bin').pipe(
                    Effect.flatMap((file) => file.seek(-1n, 'start')),
                    Effect.scoped,
                ),
        },
        {
            label: 'a truncate to a negative length',
            refused: (sftp: FileSystem.FileSystem) =>
                sftp.open('/short.bin').pipe(
                    Effect.flatMap((file) => file.truncate(-1)),
                    Effect.scoped,
                ),
        },
        {
            label: 'a read at a negative position',
            refused: (sftp: FileSystem.FileSystem) =>
                sftp.open('/short.bin').pipe(
                    Effect.flatMap((file) => file.readAlloc(4, { position: -1n })),
                    Effect.scoped,
                ),
        },
        { label: 'a time before 1970', refused: (sftp: FileSystem.FileSystem) => sftp.utimes('/short.bin', -1, 0) },
    ])(
        'refuses $label on the remote file system as a bad argument',
        Effect.fnUntraced(function* ({ refused }) {
            const sftp = yield* serveSftp(shortReads);
            assert.strictEqual((yield* Effect.flip(refused(sftp))).reason._tag, 'BadArgument');
        }),
    );
});
