import { assert } from '@effect/vitest';
import { transfer } from '@rasm/ssh/transfer';
import { Array, Effect, FileSystem, Option, Order, Path, PathFilter, Record, Ref } from 'effect';
import { Sshd } from '#/sshd';

// --- [FIXTURES] ------------------------------------------------------------------------

const remote = Effect.gen(function* () {
    const { connection, run } = yield* Sshd.use(({ client }) => client('transfer'));
    const sftp = yield* connection.sftp;
    return { connection, run, sftp, folder: yield* sftp.makeTempDirectoryScoped() };
});

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('transfer', (it) => {
    it.effect(
        'preserves relative links, read-only directories and file times across upload and download',
        Effect.fnUntraced(function* () {
            const [{ connection, sftp, folder }, fs] = yield* Effect.all([remote, FileSystem.FileSystem]);
            const source = yield* fs.makeTempDirectoryScoped();
            const copy = yield* fs.makeTempDirectoryScoped();
            const options = { followSymlinks: false, preserveTimestamps: true };
            yield* fs.makeDirectory(`${source}/locked`);
            yield* fs.writeFileString(`${source}/locked/child`, 'child');
            yield* fs.utimes(`${source}/locked/child`, 1_700_000_000, 1_700_000_000);
            yield* fs.symlink('locked/child', `${source}/link`);
            yield* Effect.addFinalizer(() => Effect.ignore(fs.chmod(`${source}/locked`, 0o755)));
            yield* fs.chmod(`${source}/locked`, 0o555);
            yield* connection.upload(source, folder, options);
            yield* Effect.addFinalizer(() => Effect.ignore(fs.chmod(`${copy}/locked`, 0o755)));
            yield* connection.download(folder, copy, options);
            assert.deepStrictEqual([yield* sftp.readLink(`${folder}/link`), (yield* sftp.stat(`${folder}/locked`)).mode & 0o777], ['locked/child', 0o555]);
            assert.deepStrictEqual([yield* fs.readLink(`${copy}/link`), (yield* fs.stat(`${copy}/locked`)).mode & 0o777, yield* fs.readFileString(`${copy}/link`)], ['locked/child', 0o555, 'child']);
            assert.deepStrictEqual(
                Option.map((yield* fs.stat(`${copy}/locked/child`)).mtime, (time) => time.getTime()),
                Option.some(1_700_000_000_000),
            );
        }),
    );

    it.effect(
        'rejects a missing descendant of a volume root through a directory alias before writing',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = yield* fs.realPath(yield* fs.makeTempDirectoryScoped());
            yield* fs.symlink('.', `${root}/alias`);
            const volume = { ...fs, realPath: (file: string) => Effect.map(fs.realPath(file), (resolved) => path.join('/', path.relative(root, resolved))) };
            const gone = { ...fs, realPath: () => fs.realPath(`${root}/absent`) };
            const copy = (disk: FileSystem.FileSystem) => transfer({ fs: disk, path: root }, { fs: disk, path: `${root}/alias/missing/child` }, { filter: [PathFilter.exclude('*')] });
            assert.strictEqual((yield* Effect.flip(copy(gone))).reason._tag, 'NotFound');
            assert.strictEqual((yield* Effect.flip(copy(volume))).reason._tag, 'BadArgument');
            assert.deepStrictEqual(yield* fs.readDirectory(root), ['alias']);
        }),
    );

    it.effect(
        'refuses a destination link into another source directory without overwriting its files',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const source = yield* fs.makeTempDirectoryScoped();
            const target = yield* fs.makeTempDirectoryScoped();
            yield* Effect.forEach(['a', 'b'], (name) => Effect.andThen(fs.makeDirectory(`${source}/${name}`), fs.writeFileString(`${source}/${name}/file`, name)));
            yield* fs.symlink(`${source}/b`, `${target}/a`);
            const failure = yield* Effect.flip(transfer({ fs, path: source }, { fs, path: target }));
            assert.deepStrictEqual([failure.reason._tag, yield* fs.readLink(`${target}/a`), yield* fs.readFileString(`${source}/b/file`)], ['BadArgument', `${source}/b`, 'b']);
        }),
    );

    it.effect(
        'follows file and directory links, truncates old content and rejects a cycle',
        Effect.fnUntraced(function* () {
            const [{ connection, sftp, folder }, fs] = yield* Effect.all([remote, FileSystem.FileSystem]);
            const local = yield* fs.makeTempDirectoryScoped();
            yield* fs.makeDirectory(`${local}/sub`);
            yield* Effect.all([fs.writeFileString(`${local}/file`, 'top'), fs.writeFileString(`${local}/sub/file`, 'nested'), fs.symlink('file', `${local}/link`), fs.symlink('sub', `${local}/alias`)]);
            yield* sftp.writeFileString(`${folder}/file`, 'previous');
            yield* connection.upload(local, folder);
            assert.deepStrictEqual(yield* Effect.forEach(['file', 'link', 'sub/file', 'alias/file'], (name) => sftp.readFileString(`${folder}/${name}`)), ['top', 'top', 'nested', 'nested']);
            assert.deepStrictEqual([(yield* sftp.lstat(`${folder}/link`)).type, (yield* sftp.lstat(`${folder}/alias`)).type], ['File', 'Directory']);
            yield* fs.symlink('.', `${local}/loop`);
            assert.strictEqual((yield* Effect.flip(connection.upload(local, folder))).reason._tag, 'BadArgument');
        }),
    );

    it.effect(
        'reports selected files, prunes excluded directories and restores a file under an inherited exclusion',
        Effect.fnUntraced(function* () {
            const [{ connection, sftp, folder }, fs] = yield* Effect.all([remote, FileSystem.FileSystem]);
            const source = yield* fs.makeTempDirectoryScoped();
            const copy = yield* fs.makeTempDirectoryScoped();
            yield* Effect.forEach(['cache', 'out/cache', 'docs'], (name) => fs.makeDirectory(`${source}/${name}`, { recursive: true }));
            const files = { 'app.js': 'app', 'app.js.map': 'map', 'cache/kept.js': 'cached', 'out/page.js': 'page', 'out/cache/deep.js': 'deep', 'docs/guide.md': 'guide' };
            yield* Effect.forEach(Record.toEntries(files), ([file, text]) => fs.writeFileString(`${source}/${file}`, text));
            yield* fs.symlink('absent', `${source}/dangling.js`);
            const written = yield* Ref.make<readonly (readonly [string, bigint])[]>([]);
            yield* connection.upload(source, folder, { filter: ['**/*.js', '!dangling.js', PathFilter.exclude('cache')], onFile: (entry, { size }) => Ref.update(written, Array.append([entry, size] as const)) });
            assert.deepStrictEqual(
                Array.sortWith(yield* Ref.get(written), ([entry]) => entry, Order.String),
                [
                    ['app.js', 3n],
                    ['out/cache/deep.js', 4n],
                    ['out/page.js', 4n],
                ],
            );
            assert.deepStrictEqual(Array.sort(yield* sftp.readDirectory(folder, { recursive: true }), Order.String), ['app.js', 'out', 'out/cache', 'out/cache/deep.js', 'out/page.js']);
            yield* Effect.all([sftp.makeDirectory(`${folder}/logs`), sftp.makeDirectory(`${folder}/empty`)]);
            yield* Effect.all([sftp.writeFileString(`${folder}/logs/keep.log`, 'keep'), sftp.writeFileString(`${folder}/logs/debug.log`, 'debug')]);
            yield* connection.download(folder, copy, { filter: PathFilter.make([PathFilter.exclude('logs', { subtree: 'inherit' }), PathFilter.include('logs/keep.log')]) });
            assert.deepStrictEqual(Array.sort(yield* fs.readDirectory(copy, { recursive: true }), Order.String), ['app.js', 'empty', 'logs', 'logs/keep.log', 'out', 'out/cache', 'out/cache/deep.js', 'out/page.js']);
        }),
    );

    it.effect(
        'merges directories, keeps existing files by default and replaces them on request',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const source = `${folder}/source`;
            const target = `${folder}/target`;
            yield* Effect.all([sftp.makeDirectory(source), sftp.makeDirectory(target)]);
            yield* Effect.all([sftp.writeFileString(`${source}/file`, 'copied'), sftp.writeFileString(`${source}/more`, 'more'), sftp.writeFileString(`${target}/file`, 'original')]);
            yield* sftp.copy(source, target);
            yield* sftp.copy(`${source}/file`, `${target}/file`, { overwrite: undefined });
            const refusal = yield* Effect.flip(transfer({ fs: sftp, path: `${source}/file` }, { fs: sftp, path: `${target}/file` }, { existing: 'refuse' }));
            assert.deepStrictEqual([refusal.reason._tag, yield* sftp.readFileString(`${target}/file`), yield* sftp.readFileString(`${target}/more`)], ['AlreadyExists', 'original', 'more']);
            yield* sftp.copy(`${source}/file`, `${target}/file`, { overwrite: true });
            assert.strictEqual(yield* sftp.readFileString(`${target}/file`), 'copied');
        }),
    );

    it.effect(
        'preserves a dangling link copied over itself directly or through its parent alias',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const link = `${folder}/link`;
            yield* Effect.all([sftp.symlink('absent', link), sftp.symlink('.', `${folder}/alias`)]);
            yield* sftp.copy(link, link, { overwrite: true });
            yield* sftp.copy(link, `${folder}/alias/link`, { overwrite: true });
            assert.strictEqual(yield* sftp.readLink(link), 'absent');
        }),
    );

    it.effect(
        'refuses to replace an intermediate link through a directory alias and its parent but replaces a distinct link',
        Effect.fnUntraced(function* () {
            const { sftp, folder } = yield* remote;
            const source = `${folder}/source`;
            const target = `${folder}/live/target`;
            const other = `${folder}/target`;
            yield* sftp.makeDirectory(`${folder}/live/sub`, { recursive: true });
            yield* Effect.all([sftp.writeFileString(`${folder}/live/file`, 'original'), sftp.symlink('live/sub', `${folder}/alias`), sftp.symlink('middle', source), sftp.symlink('alias/../target', `${folder}/middle`), sftp.symlink('file', target), sftp.symlink('live/file', other)]);
            const failure = yield* Effect.flip(sftp.copy(source, target, { overwrite: true }));
            yield* sftp.copy(source, other, { overwrite: true });
            assert.deepStrictEqual([failure.reason._tag, yield* sftp.readLink(target), yield* sftp.readLink(other), yield* sftp.readFileString(source)], ['BadArgument', 'file', 'middle', 'original']);
        }),
    );

    it.effect(
        'merges through a directory link and replaces distinct links even when they resolve to the same directory',
        Effect.fnUntraced(function* () {
            const { folder, sftp } = yield* remote;
            const tree = `${folder}/tree`;
            const target = `${folder}/target`;
            yield* Effect.all([sftp.makeDirectory(tree), sftp.makeDirectory(`${folder}/release`), sftp.symlink('release', target)]);
            yield* Effect.all([sftp.writeFileString(`${tree}/new`, 'copied'), sftp.writeFileString(`${folder}/release/old`, 'original')]);
            yield* transfer({ fs: sftp, path: tree }, { fs: sftp, path: target });
            assert.deepStrictEqual([yield* sftp.readLink(target), yield* sftp.readFileString(`${folder}/release/new`), yield* sftp.readFileString(`${target}/old`)], ['release', 'copied', 'original']);
            yield* Effect.all([sftp.symlink('tree', `${folder}/link`), sftp.symlink('./tree', `${folder}/other`)]);
            yield* Effect.forEach([target, `${folder}/other`], (to) => sftp.copy(`${folder}/link`, to, { overwrite: true }));
            assert.deepStrictEqual(yield* Effect.all([sftp.readLink(target), sftp.readLink(`${folder}/other`), sftp.readFileString(`${target}/new`)]), ['tree', 'tree', 'copied']);
        }),
    );

    it.effect(
        'preserves a file and its link on refusal or self-copy and replaces only the link for a new file',
        Effect.fnUntraced(function* () {
            const { folder, run, sftp } = yield* remote;
            const target = { fs: sftp, path: `${folder}/target` };
            const original = `${folder}/other`;
            yield* Effect.all([run(['mkfifo', `${folder}/pipe`]), sftp.writeFileString(`${folder}/file`, 'new'), sftp.writeFileString(original, 'old'), sftp.symlink('other', target.path), sftp.symlink('.', `${folder}/alias`)]);
            const pipe = { fs: sftp, path: `${folder}/pipe` };
            const source = { fs: sftp, path: `${folder}/file` };
            const refusal = yield* Effect.flip(transfer(pipe, target));
            const blocked = yield* Effect.flip(transfer(source, pipe));
            assert.deepStrictEqual([refusal.reason._tag, blocked.reason._tag, yield* sftp.readLink(target.path)], ['BadArgument', 'BadArgument', 'other']);
            const cycle = yield* Effect.flip(sftp.copy(target.path, original, { overwrite: true }));
            assert.deepStrictEqual([cycle.reason._tag, yield* sftp.readFileString(original)], ['BadArgument', 'old']);
            yield* transfer({ fs: sftp, path: `${folder}/alias/target` }, target);
            assert.strictEqual(yield* sftp.readLink(target.path), 'other');
            yield* transfer(source, target);
            assert.deepStrictEqual([yield* sftp.readFileString(target.path), yield* sftp.readFileString(original)], ['new', 'old']);
            assert.deepStrictEqual(Array.sort(yield* sftp.readDirectory(folder), Order.String), ['alias', 'file', 'other', 'pipe', 'target']);
        }),
    );
});
